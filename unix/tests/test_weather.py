import json
import unittest
from unittest.mock import Mock, patch

from test_history import BASE, CITY_A

from duika.weather import WeatherError, WeatherProvider, https_json


def location(**overrides):
    return {
        "id": 123,
        "name": "Synthetic Place",
        "admin1": "Region",
        "country": "Country",
        "latitude": 0,
        "longitude": 0,
        **overrides,
    }


def weather(**overrides):
    return {
        "current_units": {"temperature_2m": "°C"},
        "current": {"time": BASE, "temperature_2m": 8},
        **overrides,
    }


class ProviderTests(unittest.TestCase):
    def test_unicode_search_disambiguation_and_fixed_parameters(self):
        transport = Mock(
            return_value={
                "results": [location(), location(id=456, admin1="Other Region")]
            }
        )
        cities = WeatherProvider(transport).search("Синтетичне місто")
        self.assertEqual(len(cities), 2)
        self.assertNotEqual(cities[0].label, cities[1].label)
        host, path, params = transport.call_args.args
        self.assertEqual((host, path), ("geocoding-api.open-meteo.com", "/v1/search"))
        self.assertEqual(params["name"], "Синтетичне місто")
        self.assertEqual(params["count"], 5)
        self.assertEqual(params["language"], "en")

    def test_empty_search_and_malformed_cities(self):
        self.assertEqual(WeatherProvider(Mock(return_value={})).search("Synthetic"), [])
        for data in (
            {"results": None},
            {"results": [location(latitude=float("nan"))]},
            {"results": [location(id=True)]},
            {"results": [location(name=None)]},
        ):
            with self.subTest(data=data), self.assertRaises(WeatherError):
                WeatherProvider(Mock(return_value=data)).search("Synthetic")
        with self.assertRaises(WeatherError):
            WeatherProvider(Mock()).search(" ")

    def test_current_uses_utc_celsius_and_provider_time(self):
        transport = Mock(return_value=weather())
        observation = WeatherProvider(transport, clock=lambda: BASE + 60).current(
            CITY_A
        )
        self.assertEqual((observation.timestamp, observation.temperature), (BASE, 8))
        host, path, params = transport.call_args.args
        self.assertEqual((host, path), ("api.open-meteo.com", "/v1/forecast"))
        self.assertEqual(params["current"], "temperature_2m")
        self.assertEqual(params["timeformat"], "unixtime")
        self.assertEqual(params["timezone"], "UTC")
        self.assertEqual(params["temperature_unit"], "celsius")

    def test_missing_units_bad_numbers_and_stale_observations_are_rejected(self):
        for data in (
            weather(current=None),
            weather(current_units={"temperature_2m": "°F"}),
            weather(current={"time": BASE, "temperature_2m": True}),
            weather(current={"time": BASE, "temperature_2m": float("nan")}),
            weather(current={"time": BASE + 301, "temperature_2m": 8}),
            weather(current={"time": BASE - 3601, "temperature_2m": 8}),
        ):
            with self.subTest(data=data), self.assertRaises(WeatherError):
                WeatherProvider(Mock(return_value=data), clock=lambda: BASE).current(
                    CITY_A
                )

    def test_https_does_not_follow_redirects_and_bounds_payloads(self):
        response = Mock(status=200)
        response.getheader.return_value = "application/json; charset=utf-8"
        response.read.return_value = json.dumps(weather()).encode()
        connection = Mock()
        connection.getresponse.return_value = response
        with patch(
            "duika.weather.http.client.HTTPSConnection", return_value=connection
        ) as constructor:
            self.assertEqual(
                https_json(
                    "api.open-meteo.com", "/v1/forecast", {"current": "temperature_2m"}
                ),
                weather(),
            )
            constructor.assert_called_once_with("api.open-meteo.com", timeout=8)
            self.assertEqual(response.read.call_args.args, (1_000_001,))
            response.status = 302
            with self.assertRaises(WeatherError):
                https_json("api.open-meteo.com", "/v1/forecast", {})
        self.assertTrue(connection.close.called)
        with self.assertRaises(WeatherError):
            https_json("unapproved.invalid", "/", {})

    def test_invalid_json_and_oversized_responses_fail_safely(self):
        response = Mock(status=200)
        response.getheader.return_value = "application/json"
        connection = Mock()
        connection.getresponse.return_value = response
        with patch(
            "duika.weather.http.client.HTTPSConnection", return_value=connection
        ):
            for payload in (b"not JSON", b"[]", b"x" * 1_000_001):
                response.read.return_value = payload
                with self.subTest(length=len(payload)), self.assertRaises(WeatherError):
                    https_json("api.open-meteo.com", "/v1/forecast", {})

"""Fixed-host Open-Meteo HTTPS requests; no credentials or implicit location."""

import http.client
import json
import math
import time
from dataclasses import dataclass
from urllib.parse import urlencode

from .core import HeaterError


class WeatherError(HeaterError):
    pass


def number(value, low, high):
    if (
        type(value) not in (int, float)
        or not math.isfinite(value)
        or not low <= value <= high
    ):
        raise WeatherError("Некоректна відповідь сервісу погоди.")
    return float(value)


@dataclass(frozen=True)
class City:
    id: str
    name: str
    region: str
    country: str
    latitude: float
    longitude: float

    def __post_init__(self):
        if (
            not isinstance(self.id, str)
            or not self.id.strip()
            or not isinstance(self.name, str)
            or not self.name.strip()
            or not isinstance(self.region, str)
            or not isinstance(self.country, str)
            or not self.country.strip()
        ):
            raise WeatherError("Некоректний вибір міста.")
        number(self.latitude, -90, 90)
        number(self.longitude, -180, 180)

    @property
    def label(self):
        return ", ".join(
            value for value in (self.name, self.region, self.country) if value
        )

    @classmethod
    def parse(cls, data):
        if (
            not isinstance(data, dict)
            or type(data.get("id")) is not int
            or data["id"] <= 0
            or not isinstance(data.get("name"), str)
            or not data["name"].strip()
            or not isinstance(data.get("country"), str)
            or not data["country"].strip()
            or not isinstance(data.get("admin1", ""), str)
        ):
            raise WeatherError("Некоректна відповідь пошуку міст.")
        return cls(
            str(data["id"]),
            data["name"],
            data.get("admin1", ""),
            data["country"],
            number(data.get("latitude"), -90, 90),
            number(data.get("longitude"), -180, 180),
        )


@dataclass(frozen=True)
class Observation:
    timestamp: float
    temperature: float


def https_json(host, path, parameters):
    # No redirects: requests stay on the two fixed provider HTTPS hosts.
    if host not in ("api.open-meteo.com", "geocoding-api.open-meteo.com"):
        raise WeatherError("Неприпустимий сервіс погоди.")
    connection = http.client.HTTPSConnection(host, timeout=8)
    try:
        connection.request(
            "GET",
            path + "?" + urlencode(parameters),
            headers={"Accept": "application/json", "User-Agent": "Duika/1.2"},
        )
        response = connection.getresponse()
        if (
            response.status != 200
            or response.getheader("Content-Type", "").split(";")[0]
            != "application/json"
        ):
            raise WeatherError("Сервіс погоди тимчасово недоступний.")
        payload = response.read(1_000_001)
        if len(payload) > 1_000_000:
            raise WeatherError("Завелика відповідь сервісу погоди.")
        result = json.loads(payload)
        if not isinstance(result, dict) or result.get("error"):
            raise WeatherError("Некоректна відповідь сервісу погоди.")
        return result
    except (OSError, ValueError, http.client.HTTPException) as error:
        raise WeatherError(
            "Не вдалося отримати погоду. Керування дуйкою працює далі."
        ) from error
    finally:
        connection.close()


class WeatherProvider:
    def __init__(self, transport=https_json, clock=time.time):
        self.transport, self.clock = transport, clock

    def search(self, query):
        query = query.strip()
        if not 2 <= len(query) <= 100:
            raise WeatherError("Введіть від 2 до 100 символів назви міста.")
        data = self.transport(
            "geocoding-api.open-meteo.com",
            "/v1/search",
            {"name": query, "count": 5, "language": "uk", "format": "json"},
        )
        if not isinstance(data, dict) or not isinstance(data.get("results", []), list):
            raise WeatherError("Некоректна відповідь пошуку міст.")
        cities = [City.parse(item) for item in data.get("results", [])[:5]]
        return list({city.id: city for city in cities}.values())

    def current(self, city):
        data = self.transport(
            "api.open-meteo.com",
            "/v1/forecast",
            {
                "latitude": city.latitude,
                "longitude": city.longitude,
                "current": "temperature_2m",
                "temperature_unit": "celsius",
                "timeformat": "unixtime",
                "timezone": "UTC",
            },
        )
        if (
            not isinstance(data, dict)
            or not isinstance(data.get("current"), dict)
            or not isinstance(data.get("current_units"), dict)
            or data["current_units"].get("temperature_2m") != "°C"
        ):
            raise WeatherError("Некоректна відповідь сервісу погоди.")
        timestamp = number(data["current"].get("time"), 1, self.clock() + 300)
        if self.clock() - timestamp > 3600:
            raise WeatherError(
                "Сервіс повернув застарілу погоду; нову точку не додано."
            )
        return Observation(
            timestamp, number(data["current"].get("temperature_2m"), -100, 70)
        )

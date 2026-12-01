import asyncio
import math
import sqlite3
import tempfile
import threading
import unittest
from dataclasses import dataclass, replace
from pathlib import Path
from unittest.mock import Mock, patch

from duika.core import Snapshot
from duika.history import History, HistoryStore
from duika.weather import City, Observation
from test_core import report

BASE = 1_800_000_000
DEVICE = "synthetic-heater"
OTHER = "other-synthetic-heater"
CITY_A = City("synthetic-city-a", "Synthetic Place", "Region A", "Country A", 0, 0)
CITY_B = City("synthetic-city-b", "Synthetic Place", "Region B", "Country B", 1, 1)


@dataclass(frozen=True)
class Prediction:
    status: str = "available"
    lower_minutes: int | None = 15
    upper_minutes: int | None = 25
    median_seconds: float | None = 900
    analogue_count: int = 6
    weather_used: bool = False
    alert: object = "synthetic alert"

    @property
    def message(self):
        return self.status

    def requires_recording_observation(self, reading):
        return False

    def updating_observation(self, reading, now):
        if (
            reading.temperature is not None
            and reading.target is not None
            and math.floor(reading.target * 10 + 0.5)
            - math.floor(reading.temperature * 10 + 0.5)
            < 10
        ):
            return replace(
                self,
                status="nearTarget",
                lower_minutes=None,
                upper_minutes=None,
                median_seconds=None,
            )
        return (
            replace(
                self,
                status="available",
                lower_minutes=15,
                upper_minutes=25,
                median_seconds=900,
            )
            if self.status == "nearTarget"
            else self
        )

    def withholding(self, status):
        return replace(
            self,
            status=status,
            lower_minutes=None,
            upper_minutes=None,
            median_seconds=None,
            analogue_count=0,
            weather_used=False,
            alert=None,
        )


def predictor(room, outdoor, now, **_kwargs):
    return (
        Prediction(weather_used=bool(outdoor))
        if room
        else Prediction().withholding("learning")
    )


def state(**changes):
    return Snapshot.parse(report(D03102=1, D0310E=22, D03224=210, D0313F=65) | changes)


class PredictionLifecycleTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.store = HistoryStore(Path(self.temporary.name) / "history.sqlite3")
        self.at = BASE
        self.predictor = Mock(side_effect=predictor)
        self.history = History(
            self.store, clock=lambda: self.at, predictor=self.predictor
        )

    def test_restart_requires_fresh_read_and_learning_query_ignores_chart_range(self):
        self.store.room(DEVICE, BASE - 2 * 86400, state(D03224=200))
        self.store.room(DEVICE, BASE - 31 * 86400, state(D03224=190))
        self.store.room(OTHER, BASE - 60, state(DeviceId=OTHER, D03224=250))
        self.history.select_device(DEVICE)
        self.assertEqual(self.history.prediction.status, "freshObservation")
        self.history.record(DEVICE, state())
        rows = self.predictor.call_args.args[0]
        self.assertEqual([row.timestamp for row in rows], [BASE - 2 * 86400, BASE])
        self.assertNotIn(25, [row.temperature for row in rows])
        restarted = History(self.store, clock=lambda: self.at, predictor=self.predictor)
        restarted.select_device(DEVICE)
        self.assertEqual(restarted.prediction.status, "freshObservation")
        self.assertIsNone(restarted.prediction.lower_minutes)
        self.assertIsNone(restarted.prediction.alert)
        restarted.record(DEVICE, state())
        self.assertEqual(restarted.prediction.status, "available")

    def test_sampling_and_cheap_display_guards_do_not_retrain_or_query(self):
        self.history.record(DEVICE, state())
        self.predictor.reset_mock()
        with patch.object(self.store, "rows", wraps=self.store.rows) as queries:
            self.at += 15
            self.history.record(DEVICE, state())
            for _ in range(5):
                self.history.refresh_prediction_state()
            self.predictor.assert_not_called()
            queries.assert_not_called()
        self.assertEqual(self.history.prediction.status, "available")

    def test_latest_unsaved_temperature_crossing_floor_suppresses_eta_but_keeps_live_alert(
        self,
    ):
        self.history.record(DEVICE, state())
        for offset, raw in ((15, 211), (30, 216)):
            self.at = BASE + offset
            self.history.record(DEVICE, state(D03224=raw))
            self.assertEqual(self.history.prediction.status, "nearTarget")
            self.assertIsNone(self.history.prediction.lower_minutes)
            self.assertEqual(self.history.prediction.alert, "synthetic alert")
        self.assertEqual(len(self.store.rows("room", DEVICE, BASE, self.at)), 1)
        self.at = BASE + 45
        self.history.record(DEVICE, state(D03224=209))
        self.assertEqual(self.history.prediction.status, "available")
        self.assertEqual(len(self.store.rows("room", DEVICE, BASE, self.at)), 1)
        self.at = BASE + 60
        self.history.record(DEVICE, state(D03224=209))
        self.assertEqual(self.history.prediction.status, "available")
        self.assertEqual(len(self.store.rows("room", DEVICE, BASE, self.at)), 2)

    def test_disconnect_is_unknown_not_a_new_observed_off_start(self):
        self.history.record(DEVICE, state())
        self.at += 15
        self.history.record(DEVICE, None)
        self.assertEqual(self.history.prediction.status, "offline")
        self.assertIsNone(self.history.prediction.alert)
        gap = self.store.rows("room", DEVICE, BASE, self.at)[-1]
        self.assertIsNone(gap.power)
        self.assertIsNone(gap.mode)
        self.at += 15
        self.history.record(DEVICE, state())
        self.assertEqual(self.history.prediction.status, "available")
        self.assertEqual(
            [row.power for row in self.store.rows("room", DEVICE, BASE, self.at)],
            [1, None, 1],
        )

    def test_stale_unknown_off_and_non_auto_suppress_without_manual_commands(self):
        self.history.record(DEVICE, state())
        self.assertEqual(self.history.prediction_expires_at, BASE + 90)
        self.at += 91
        self.history.refresh_prediction_state()
        self.assertEqual(self.history.prediction.status, "stale")
        self.assertIsNone(self.history.prediction.alert)
        for changes, expected in (
            ({"D03102": 0}, "off"),
            ({"D0310C": 66}, "nonAuto"),
            ({"D03224": None}, "unknown"),
        ):
            self.at += 15
            self.history.record(DEVICE, state(**changes))
            self.assertEqual(self.history.prediction.status, expected)
            self.assertIsNone(self.history.prediction.alert)

    def test_device_change_withholds_until_fresh_and_does_not_mix_cache(self):
        self.history.record(DEVICE, state())
        self.store.room(OTHER, BASE, state(DeviceId=OTHER, D03224=200))
        self.history.select_device(OTHER)
        self.assertEqual(self.history.prediction.status, "freshObservation")
        self.history.record(OTHER, state(DeviceId=OTHER, D03224=200))
        self.assertEqual(
            {row.temperature for row in self.predictor.call_args.args[0]}, {20.0}
        )

    def test_projection_failure_is_contained_without_raw_history_changes(self):
        self.history.record(DEVICE, state())
        self.at += 15
        with patch.object(
            Prediction,
            "updating_observation",
            side_effect=ValueError("synthetic projection failure"),
        ):
            self.history.record(DEVICE, state())
        self.assertEqual(self.history.prediction.status, "storageUnavailable")
        self.assertEqual(len(self.store.rows("room", DEVICE, BASE, self.at)), 1)
        self.at = BASE + 60
        self.history.record(DEVICE, state())
        self.assertEqual(self.history.prediction.status, "available")

    def test_storage_failure_clears_learned_prediction_but_collection_can_recover(self):
        self.history.record(DEVICE, state())
        self.at += 60
        with patch.object(
            self.store,
            "room",
            side_effect=sqlite3.OperationalError("synthetic failure"),
        ):
            self.history.record(DEVICE, state())
        self.assertEqual(self.history.prediction.status, "storageUnavailable")
        self.assertIsNone(self.history.prediction.alert)
        self.history.record(DEVICE, state())
        self.assertEqual(self.history.prediction.status, "available")


class PredictionWeatherTests(unittest.IsolatedAsyncioTestCase):
    async def test_city_change_and_weather_failure_clear_affected_weather_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            store = HistoryStore(Path(directory) / "history.sqlite3")
            store.select_city(CITY_A)
            store.outdoor(CITY_A.id, Observation(BASE - 60, 8))
            store.outdoor(CITY_B.id, Observation(BASE - 60, -8))
            provider = Mock()
            provider.current.side_effect = OSError("synthetic unavailable")
            derive = Mock(side_effect=predictor)
            history = History(store, provider, clock=lambda: BASE, predictor=derive)
            history.record(DEVICE, state())
            self.assertTrue(history.prediction.weather_used)
            history.choose_city(CITY_B)
            self.assertEqual(derive.call_args.args[1], [(BASE - 60, -8)])
            history.finish_weather(await history.weather())
            self.assertTrue(history.weather_error)
            self.assertEqual(derive.call_args.args[1], [])
            self.assertFalse(history.prediction.weather_used)

    async def test_pending_weather_does_not_delay_the_stale_display_guard(self):
        with tempfile.TemporaryDirectory() as directory:
            entered, release = threading.Event(), threading.Event()

            def current(_city):
                entered.set()
                if not release.wait(3):
                    raise TimeoutError("synthetic release timeout")
                return Observation(BASE, 8)

            store = HistoryStore(Path(directory) / "history.sqlite3")
            provider = Mock(current=current)
            at = [BASE]
            derive = Mock(side_effect=predictor)
            history = History(store, provider, clock=lambda: at[0], predictor=derive)
            history.record(DEVICE, state())
            history.choose_city(CITY_A)
            pending = asyncio.create_task(history.weather())
            self.assertTrue(await asyncio.to_thread(entered.wait, 2))
            derive.reset_mock()
            at[0] += 91
            history.refresh_prediction_state()
            self.assertEqual(history.prediction.status, "stale")
            self.assertIsNone(history.prediction.alert)
            derive.assert_not_called()
            release.set()
            history.finish_weather(await pending)
            self.assertEqual(history.prediction.status, "stale")


class PredictionPublicationTests(unittest.IsolatedAsyncioTestCase):
    async def test_weather_worker_never_publishes_and_old_city_outcomes_cannot_clear_new_cache(
        self,
    ):
        for failure in (None, "weather", "storage"):
            with (
                self.subTest(failure=failure),
                tempfile.TemporaryDirectory() as directory,
            ):
                store = HistoryStore(Path(directory) / "history.sqlite3")
                store.select_city(CITY_A)
                store.outdoor(CITY_A.id, Observation(BASE - 60, 8))
                store.outdoor(CITY_B.id, Observation(BASE - 60, -8))
                provider = Mock()
                provider.current.return_value = Observation(BASE, 9)
                if failure == "weather":
                    provider.current.side_effect = OSError("synthetic provider failure")
                derive = Mock(side_effect=predictor)
                history = History(store, provider, clock=lambda: BASE, predictor=derive)
                history.record(DEVICE, state())
                before = history.prediction
                derive.reset_mock()
                if failure == "storage":
                    with patch.object(
                        store,
                        "outdoor",
                        side_effect=sqlite3.OperationalError("synthetic write failure"),
                    ):
                        outcome = await history.weather()
                else:
                    outcome = await history.weather()
                derive.assert_not_called()
                self.assertIs(history.prediction, before)
                self.assertFalse(history.weather_error)
                history.choose_city(CITY_B)
                self.assertEqual(derive.call_args.args[1], [(BASE - 60, -8)])
                current = history.prediction
                derive.reset_mock()
                history.finish_weather(outcome)
                derive.assert_not_called()
                self.assertIs(history.prediction, current)
                self.assertFalse(history.weather_error)
                self.assertFalse(history.error)

    async def test_weather_completion_refits_only_current_device(self):
        with tempfile.TemporaryDirectory() as directory:
            store = HistoryStore(Path(directory) / "history.sqlite3")
            store.select_city(CITY_A)
            provider = Mock()
            provider.current.return_value = Observation(BASE, 8)
            derive = Mock(side_effect=predictor)
            history = History(store, provider, clock=lambda: BASE, predictor=derive)
            history.record(DEVICE, state())
            outcome = await history.weather()
            history.record(OTHER, state(DeviceId=OTHER, D03224=200))
            history.finish_weather(outcome)
            self.assertEqual(history.device_id, OTHER)
            self.assertEqual(
                {row.temperature for row in derive.call_args.args[0]}, {20.0}
            )


class CriticalObservationTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.store = HistoryStore(Path(self.temporary.name) / "history.sqlite3")
        self.at = BASE - 60
        self.history = History(self.store, clock=lambda: self.at)

    def record(self, offset, raw, *, power=True, heating=65):
        self.at = BASE + offset
        self.history.record(
            DEVICE, state(D03224=raw, D03102=int(power), D0313F=heating)
        )

    def seed_completed_sessions(self):
        for index in range(10, 0, -1):
            begin = BASE - index * 86400
            self.store.room(DEVICE, begin - 60, state(D03102=0, D03224=200))
            for minute in range(31):
                self.store.room(
                    DEVICE,
                    begin + minute * 60,
                    state(D03224=200 + math.floor(minute * 0.5 + 0.5)),
                )
            self.store.room(DEVICE, begin + 1860, state(D03102=0, D03224=215))

    def test_first_near_target_hit_before_five_minutes_survives_later_refit(self):
        self.record(-60, 200, power=False)
        for offset, raw in (
            (0, 200),
            (60, 205),
            (120, 208),
            (180, 210),
            (240, 210),
            (255, 215),
            (270, 210),
            (285, 210),
            (300, 210),
            (315, 210),
            (330, 210),
            (345, 210),
            (360, 215),
        ):
            self.record(offset, raw)
        observed = self.store.rows("room", DEVICE, BASE, BASE + 360)
        self.assertIn(
            (BASE + 255, 21.5), [(row.timestamp, row.temperature) for row in observed]
        )
        self.record(420, 215, power=False)
        self.assertEqual(self.history.prediction.validation.completed_sessions, 0)
        restarted = History(self.store, clock=lambda: self.at)
        restarted.select_device(DEVICE)
        self.assertEqual(restarted.prediction.validation.completed_sessions, 0)

    def test_first_slow_checkpoint_is_recorded_before_recovery_and_survives_restart(
        self,
    ):
        self.seed_completed_sessions()
        self.record(-60, 200, power=False)
        for offset in range(0, 841, 60):
            self.record(offset, 200)
        self.record(855, 200, heating=66)
        self.record(900, 200, heating=66)
        self.record(915, 210, heating=66)
        observed = self.store.rows("room", DEVICE, BASE + 855, self.at)
        self.assertIn(
            (BASE + 900, 20.0), [(row.timestamp, row.temperature) for row in observed]
        )
        self.assertIsNotNone(self.history.prediction.alert)
        self.history.choose_city(CITY_A)
        self.assertIsNotNone(self.history.prediction.alert)
        restarted = History(self.store, clock=lambda: self.at)
        restarted.select_device(DEVICE)
        restarted.record(DEVICE, state(D03224=210, D0313F=66))
        self.assertIsNotNone(restarted.prediction.alert)
        self.assertEqual(restarted.prediction.alert.actual_rise, 0)

    def test_storage_unavailable_survives_unsaved_valid_polls_during_outage(self):
        self.record(0, 210)
        self.history.storage_failed("synthetic storage outage")
        self.at += 15
        with (
            patch.object(
                self.store,
                "room",
                side_effect=sqlite3.OperationalError("synthetic outage"),
            ),
            patch.object(
                self.store,
                "rows",
                side_effect=sqlite3.OperationalError("synthetic outage"),
            ),
        ):
            self.history.record(DEVICE, state())
        self.assertEqual(self.history.prediction.status, "storageUnavailable")

    def test_recovered_checkpoint_cannot_turn_into_false_slow_alert_on_later_dip(self):
        self.seed_completed_sessions()
        self.record(-60, 200, power=False)
        for offset in range(0, 841, 60):
            self.record(offset, 200)
        self.record(855, 200, heating=66)
        self.record(900, 206, heating=66)
        self.record(915, 200, heating=66)
        self.record(930, 200, heating=66)
        observed = self.store.rows("room", DEVICE, BASE + 855, self.at)
        self.assertIn(
            (BASE + 900, 20.6), [(row.timestamp, row.temperature) for row in observed]
        )
        self.assertIsNone(self.history.prediction.alert)
        self.history.choose_city(CITY_A)
        self.assertIsNone(self.history.prediction.alert)
        restarted = History(self.store, clock=lambda: self.at)
        restarted.select_device(DEVICE)
        restarted.record(DEVICE, state(D03224=200, D0313F=66))
        self.assertIsNone(restarted.prediction.alert)

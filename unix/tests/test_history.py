import asyncio
import os
import sqlite3
import stat
import tempfile
import threading
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock, patch

from duika.core import Snapshot
from duika.history import (
    WEATHER_GAP,
    History,
    HistoryStore,
    RoomRow,
    data_path,
    segments,
)
from duika.weather import City, Observation
from test_core import report

BASE = 1_800_000_000
CITY_A = City("synthetic-city-a", "Synthetic Place", "Region A", "Country A", 0, 0)
CITY_B = City("synthetic-city-b", "Synthetic Place", "Region B", "Country B", 1, 1)


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name) / "private/history.sqlite3"
        self.store = HistoryStore(self.path)
        self.state = Snapshot.parse(report())

    def test_private_data_path_ignores_relative_or_empty_xdg_setting(self):
        fallback = Path.home() / ".local/share/duika/history.sqlite3"
        for value in ("", "relative-directory"):
            with patch.dict(os.environ, {"XDG_DATA_HOME": value}):
                self.assertEqual(data_path(), fallback)
        with patch.dict(os.environ, {"XDG_DATA_HOME": str(self.path.parent)}):
            self.assertEqual(data_path(), self.path.parent / "duika/history.sqlite3")

    def test_private_persistence_sorted_inclusive_ranges_and_upsert(self):
        self.store.room(self.state.device_id, BASE + 60, self.state)
        self.store.room(self.state.device_id, BASE, self.state)
        self.store.room(self.state.device_id, BASE, replace(self.state, target=23))
        rows = HistoryStore(self.path).rows(
            "room", self.state.device_id, BASE, BASE + 60
        )
        self.assertEqual([row.timestamp for row in rows], [BASE, BASE + 60])
        self.assertEqual(rows[0].target, 23)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.path.parent.stat().st_mode), 0o700)
        self.assertEqual(
            len(self.store.rows("room", self.state.device_id, BASE, BASE)), 1
        )

    def test_device_isolation_and_state_identity_check(self):
        other = replace(self.state, device_id="other-synthetic-heater", temperature=25)
        self.store.room(self.state.device_id, BASE, self.state)
        self.store.room(other.device_id, BASE, other)
        self.assertEqual(
            self.store.rows("room", self.state.device_id, BASE, BASE)[0].temperature,
            21.5,
        )
        self.assertEqual(
            self.store.rows("room", other.device_id, BASE, BASE)[0].temperature, 25
        )
        with self.assertRaises(ValueError):
            self.store.room(other.device_id, BASE + 1, self.state)
        self.assertEqual(self.store.rows("room", "' OR 1=1 --", 0, BASE), [])

    def test_cities_are_persisted_and_outdoor_never_mixes(self):
        self.store.select_city(CITY_A)
        self.store.outdoor(CITY_A.id, Observation(BASE, 8))
        self.store.outdoor(CITY_B.id, Observation(BASE, -4))
        self.store.outdoor(CITY_A.id, Observation(BASE, 9))
        self.store.select_city(CITY_B)
        self.assertEqual(HistoryStore(self.path).selected_city(), CITY_B)
        self.assertEqual(self.store.rows("outdoor", CITY_A.id, BASE, BASE), [(BASE, 9)])
        self.assertEqual(
            self.store.rows("outdoor", CITY_B.id, BASE, BASE), [(BASE, -4)]
        )
        self.assertEqual(self.store.latest_weather(CITY_A.id), (BASE, 9))

    def test_bad_queries_and_samples_are_rejected(self):
        for args in (
            ("room", "id", 2, 1),
            ("unknown", "id", 0, 1),
            ("room", "id", float("nan"), 2),
            ("room", "", 0, 1),
        ):
            with self.subTest(args=args), self.assertRaises(ValueError):
                self.store.rows(*args)
        with self.assertRaises(ValueError):
            self.store.outdoor(CITY_A.id, Observation(BASE, float("nan")))

    def test_queries_do_not_delete_older_history(self):
        self.store.room(self.state.device_id, BASE, self.state)
        self.assertEqual(
            self.store.rows("room", self.state.device_id, BASE + 1, BASE + 2), []
        )
        self.assertEqual(
            len(self.store.rows("room", self.state.device_id, BASE, BASE)), 1
        )


class SamplingTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.store = HistoryStore(Path(self.temporary.name) / "history.sqlite3")
        self.at = BASE
        self.history = History(self.store, clock=lambda: self.at)
        self.state = Snapshot.parse(report())

    def rows(self):
        return self.store.rows("room", self.state.device_id, BASE, self.at)

    def test_one_minute_and_real_state_changes(self):
        self.history.record(self.state.device_id, self.state)
        self.at += 15
        self.history.record(self.state.device_id, replace(self.state, temperature=22))
        self.assertEqual(len(self.rows()), 1)
        self.at += 45
        self.history.record(self.state.device_id, self.state)
        self.assertEqual(len(self.rows()), 2)
        for changes in ({"target": 23}, {"mode": 66}, {"heating": 65}, {"power": True}):
            self.at += 1
            self.state = replace(self.state, **changes)
            self.history.record(self.state.device_id, self.state)
        self.assertEqual(len(self.rows()), 6)

    def test_disconnect_and_missing_temperatures_make_gaps(self):
        self.history.record(self.state.device_id, self.state)
        self.at += 15
        self.history.record(self.state.device_id, None)
        self.at += 15
        self.history.record(self.state.device_id, None)
        self.assertEqual(len(self.rows()), 2)
        self.at += 15
        self.history.record(self.state.device_id, self.state)
        self.assertEqual(
            [
                part
                for part in segments(
                    [(r.timestamp, r.temperature) for r in self.rows()], 90
                )
            ],
            [[(BASE, 21.5)], [(BASE + 45, 21.5)]],
        )
        self.at += 15
        self.history.record(self.state.device_id, replace(self.state, temperature=None))
        self.assertIsNone(self.rows()[-1].temperature)

    def test_brief_missing_sensor_reading_is_recorded_and_breaks_line(self):
        for offset, temperature in ((0, 21.5), (15, None), (30, 22.0)):
            self.at = BASE + offset
            self.history.record(
                self.state.device_id, replace(self.state, temperature=temperature)
            )
        points = [(row.timestamp, row.temperature) for row in self.rows()]
        self.assertEqual(points, [(BASE, 21.5), (BASE + 15, None), (BASE + 30, 22.0)])
        self.assertEqual(segments(points, 90), [[(BASE, 21.5)], [(BASE + 30, 22.0)]])

    def test_sleep_does_not_fill_a_gap_or_invent_measurements(self):
        self.history.record(self.state.device_id, self.state)
        self.at += 3600
        self.history.record(self.state.device_id, self.state)
        parts = segments([(r.timestamp, r.temperature) for r in self.rows()], 90)
        self.assertEqual(len(parts), 2)
        self.assertTrue(all(len(part) == 1 for part in parts))

    def test_weather_missing_interval_splits_the_line(self):
        self.assertEqual(len(segments([(BASE, 8), (BASE + 1800, 9)], WEATHER_GAP)), 2)

    def test_storage_initialization_failure_is_contained(self):
        with patch(
            "duika.history.HistoryStore",
            side_effect=sqlite3.OperationalError("synthetic failure"),
        ):
            history = History()
        self.assertIsNone(history.store)
        self.assertTrue(history.error)
        history.record(self.state.device_id, self.state)

    def test_storage_failure_is_contained(self):
        self.history.store = Mock()
        self.history.store.room.side_effect = sqlite3.OperationalError(
            "synthetic failure"
        )
        self.history.record(self.state.device_id, self.state)
        self.assertTrue(self.history.error)
        self.assertEqual(self.history.last, {})

    def test_active_target_and_actual_activity_are_independent(self):
        row = RoomRow(BASE, 21, 23, 1, 0, -16)
        self.assertEqual(row.active_target, 23)
        self.assertEqual(row.activity, "idle")
        self.assertIsNone(replace(row, power=0).active_target)
        self.assertIsNone(replace(row, mode=66).active_target)
        self.assertIsNone(replace(row, target=None).active_target)
        self.assertEqual(replace(row, heating=None).activity, "unknown")
        self.assertEqual(replace(row, heating=65).activity, "heating")
        self.assertEqual(replace(row, heating=0).activity, "fan")
        self.assertEqual(replace(row, power=0, heating=65).activity, "off")


class WeatherCollectionTests(unittest.IsolatedAsyncioTestCase):
    async def test_late_reply_from_old_city_is_discarded(self):
        with tempfile.TemporaryDirectory() as directory:
            entered, release = threading.Event(), threading.Event()

            def current(city):
                if city.id == CITY_A.id:
                    entered.set()
                    if not release.wait(3):
                        raise TimeoutError("synthetic release timeout")
                return Observation(BASE, 8)

            provider = Mock(current=current)
            store = HistoryStore(Path(directory) / "history.sqlite3")
            history = History(store, provider, clock=lambda: BASE)
            history.choose_city(CITY_A)
            task = asyncio.create_task(history.weather())
            self.assertTrue(await asyncio.to_thread(entered.wait, 2))
            history.choose_city(CITY_B)
            release.set()
            history.finish_weather(await task)
            self.assertEqual(store.rows("outdoor", CITY_A.id, BASE, BASE), [])
            self.assertEqual(store.rows("outdoor", CITY_B.id, BASE, BASE), [])
            history.finish_weather(await history.weather())
            self.assertEqual(store.rows("outdoor", CITY_B.id, BASE, BASE), [(BASE, 8)])

    async def test_weather_uses_observation_time_and_fifteen_minute_cadence(self):
        with tempfile.TemporaryDirectory() as directory:
            store = HistoryStore(Path(directory) / "history.sqlite3")
            provider = Mock()
            provider.current.return_value = Observation(BASE - 60, 8)
            at = [BASE]
            history = History(store, provider, clock=lambda: at[0])
            history.choose_city(CITY_A)
            history.finish_weather(await history.weather())
            history.finish_weather(await history.weather())
            provider.current.assert_called_once_with(CITY_A)
            self.assertEqual(store.latest_weather(CITY_A.id), (BASE - 60, 8))
            at[0] += 900
            history.finish_weather(await history.weather())
            self.assertEqual(provider.current.call_count, 2)

    async def test_weather_failure_does_not_stop_room_collection(self):
        with tempfile.TemporaryDirectory() as directory:
            store = HistoryStore(Path(directory) / "history.sqlite3")
            provider = Mock()
            provider.current.side_effect = OSError("synthetic unavailable")
            history = History(store, provider, clock=lambda: BASE)
            history.choose_city(CITY_A)
            history.finish_weather(await history.weather())
            self.assertTrue(history.weather_error)
            state = Snapshot.parse(report())
            history.record(state.device_id, state)
            self.assertEqual(len(store.rows("room", state.device_id, BASE, BASE)), 1)

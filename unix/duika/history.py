"""Private SQLite history and independent room/weather collection."""

import asyncio
import math
import os
import sqlite3
import time
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

from .weather import City, WeatherError, WeatherProvider

RANGES = (
    (3, "3 hours"),
    (12, "12 hours"),
    (24, "24 hours"),
    (72, "3 days"),
    (168, "7 days"),
)
ROOM_GAP = 90
WEATHER_GAP = 1350


def data_path():
    configured = os.environ.get("XDG_DATA_HOME")
    base = (
        Path(configured)
        if configured and Path(configured).is_absolute()
        else Path.home() / ".local/share"
    )
    return base / "duika/history.sqlite3"


def timestamp(value):
    if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
        raise ValueError("Invalid UTC timestamp")
    return value


def identity(value):
    if not isinstance(value, str) or not value.strip() or len(value) > 256:
        raise ValueError("Invalid history identity")
    return value


@dataclass(frozen=True)
class RoomRow:
    timestamp: float
    temperature: float | None
    target: int | None
    power: int | None
    mode: int | None
    heating: int | None

    @property
    def active_target(self):
        return self.target if self.power == 1 and self.mode == 0 else None

    @property
    def activity(self):
        if self.power is None:
            return "gap"
        if self.power == 0:
            return "off"
        return {65: "heating", 66: "heating", 67: "heating", -16: "idle", 0: "fan"}.get(
            self.heating, "unknown"
        )


class HistoryStore:
    def __init__(self, path=None):
        self.path = Path(path) if path is not None else data_path()
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        descriptor = os.open(self.path, os.O_CREAT | os.O_RDWR, 0o600)
        os.close(descriptor)
        self.path.chmod(0o600)
        with self.connect() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS room(
                    device_id TEXT NOT NULL, ts REAL NOT NULL, temperature REAL,
                    target INTEGER, power INTEGER, mode INTEGER, heating INTEGER,
                    PRIMARY KEY(device_id, ts));
                CREATE TABLE IF NOT EXISTS outdoor(
                    city_id TEXT NOT NULL, ts REAL NOT NULL, temperature REAL NOT NULL,
                    PRIMARY KEY(city_id, ts));
                CREATE TABLE IF NOT EXISTS city(
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1), id TEXT NOT NULL,
                    name TEXT NOT NULL, region TEXT NOT NULL, country TEXT NOT NULL,
                    latitude REAL NOT NULL, longitude REAL NOT NULL);
            """)

    @contextmanager
    def connect(self):
        db = sqlite3.connect(self.path, timeout=2)
        try:
            with db:
                yield db
        finally:
            db.close()

    def room(self, device_id, at, state):
        if state is not None and state.device_id != device_id:
            raise ValueError("Room history identity mismatch")
        values = (
            (None,) * 5
            if state is None
            else (
                state.temperature,
                state.target,
                int(state.power),
                state.mode,
                state.heating,
            )
        )
        with self.connect() as db:
            db.execute(
                """INSERT INTO room VALUES(?,?,?,?,?,?,?)
                ON CONFLICT(device_id,ts) DO UPDATE SET temperature=excluded.temperature,
                target=excluded.target,power=excluded.power,mode=excluded.mode,heating=excluded.heating""",
                (identity(device_id), timestamp(at), *values),
            )

    def outdoor(self, city_id, observation):
        if (
            type(observation.temperature) not in (int, float)
            or not math.isfinite(observation.temperature)
            or not -100 <= observation.temperature <= 70
        ):
            raise ValueError("Invalid outdoor temperature")
        with self.connect() as db:
            db.execute(
                """INSERT INTO outdoor VALUES(?,?,?)
                ON CONFLICT(city_id,ts) DO UPDATE SET temperature=excluded.temperature""",
                (
                    identity(city_id),
                    timestamp(observation.timestamp),
                    observation.temperature,
                ),
            )

    def selected_city(self):
        with self.connect() as db:
            row = db.execute(
                "SELECT id,name,region,country,latitude,longitude FROM city WHERE singleton=1"
            ).fetchone()
        return City(*row) if row else None

    def select_city(self, city):
        with self.connect() as db:
            db.execute(
                "INSERT OR REPLACE INTO city VALUES(1,?,?,?,?,?,?)",
                (
                    identity(city.id),
                    city.name,
                    city.region,
                    city.country,
                    city.latitude,
                    city.longitude,
                ),
            )

    def rows(self, kind, owner, start, end):
        if kind not in ("room", "outdoor") or timestamp(start) > timestamp(end):
            raise ValueError("Invalid history range")
        table, column, fields = (
            ("room", "device_id", "ts,temperature,target,power,mode,heating")
            if kind == "room"
            else ("outdoor", "city_id", "ts,temperature")
        )
        with self.connect() as db:
            rows = db.execute(
                f"SELECT {fields} FROM {table} WHERE {column}=? AND ts>=? AND ts<=? ORDER BY ts",
                (identity(owner), start, end),
            ).fetchall()
        return [RoomRow(*row) for row in rows] if kind == "room" else rows

    def latest_weather(self, city_id):
        with self.connect() as db:
            return db.execute(
                "SELECT ts,temperature FROM outdoor WHERE city_id=? ORDER BY ts DESC LIMIT 1",
                (identity(city_id),),
            ).fetchone()


def segments(points, max_gap):
    """Split missing values and long gaps; never extend a line past its last reading."""
    result, current = [], []
    for at, value in points:
        if value is None or (current and at - current[-1][0] > max_gap):
            if current:
                result.append(current)
            current = []
        if value is not None:
            current.append((at, value))
    if current:
        result.append(current)
    return result


class History:
    def __init__(self, store=None, provider=None, clock=time.time, *, predictor=None):
        if predictor is None:
            from .prediction import predict

            predictor = predict
        self.predictor = predictor
        self.provider, self.clock = provider or WeatherProvider(), clock
        self.store = store
        self.error = ""
        self.weather_error = ""
        self.last = {}
        self.generation = 0
        self.weather_busy = False
        self.next_weather = 0
        self.city = None
        self.device_id = None
        self.connected = None
        self.fresh_observation = False
        self._observation = None
        self._learned_room = []
        self._empty_prediction = predictor(
            [], [], self.clock(), fresh_observation=False
        )
        self._learned_prediction = self._empty_prediction
        self.prediction = self._empty_prediction.withholding("freshObservation")
        try:
            self.store = store if store is not None else HistoryStore()
            self.city = self.store.selected_city()
        except (OSError, sqlite3.Error, ValueError, WeatherError):
            self.store = None
            self.storage_failed("History is unavailable. Heater controls still work.")

    @property
    def prediction_message(self):
        if self.prediction.status == "nearTarget":
            return "Near target — estimates require at least 1 °C remaining."
        if self.prediction.status == "validationFailed":
            return "Local validation has not passed the accuracy and coverage gates."
        return self.prediction.message

    @property
    def prediction_expires_at(self):
        if self.connected and self.fresh_observation and self._observation is not None:
            return self._observation.timestamp + ROOM_GAP
        return None

    def select_device(self, device_id):
        if device_id == self.device_id:
            self.refresh_prediction_state()
            return
        self.device_id = device_id
        self.connected = None
        self.fresh_observation = False
        self._observation = None
        self._refresh_learning(self.clock())

    @staticmethod
    def _sample_key(row):
        if (
            row is None
            or row.temperature is None
            or row.target is None
            or not math.isfinite(row.temperature)
            or not -50 <= row.temperature <= 100
            or not math.isfinite(row.target)
            or not 1 <= row.target <= 37
        ):
            return None
        return (
            row.power,
            row.mode,
            math.floor(row.target * 10 + 0.5),
            math.floor(row.temperature * 10 + 0.5),
            row.heating,
        )

    def refresh_prediction_state(self, now=None):
        now = self.clock() if now is None else now
        result = self._learned_prediction
        status = None
        latest = self._observation
        if self.store is None or result.status == "storageUnavailable":
            status = "storageUnavailable"
        elif self.connected is False:
            status = "offline"
        elif not self.fresh_observation:
            status = "freshObservation"
        elif latest is None or not 0 <= now - latest.timestamp <= ROOM_GAP:
            status = "stale"
        elif latest.power == 0:
            status = "off"
        elif latest.power != 1 or latest.mode is None:
            status = "unknown"
        elif latest.mode != 0:
            status = "nonAuto"
        elif self._sample_key(latest) is None or latest.heating not in (
            0,
            -16,
            65,
            66,
            67,
        ):
            status = "unknown"
        self.prediction = result.withholding(status) if status else result
        return self.prediction

    def _refresh_learning(self, now):
        if not self.store:
            self._clear_learning()
            return
        try:
            since = max(0, now - 30 * 86400)
            self._learned_room = (
                self.store.rows("room", self.device_id, since, now)
                if self.device_id
                else []
            )
            outdoor = (
                self.store.rows("outdoor", self.city.id, since, now)
                if self.city and not self.weather_error
                else []
            )
            self._learned_prediction = self.predictor(self._learned_room, outdoor, now)
            self._project_observation(now)
            self.refresh_prediction_state(now)
        except Exception:
            # Advisory learning must never disable manual heater controls.
            self._clear_learning()

    def _project_observation(self, now):
        if self._learned_prediction.status == "storageUnavailable":
            return
        if self._observation is not None and self.fresh_observation:
            try:
                self._learned_prediction = (
                    self._learned_prediction.updating_observation(
                        self._observation, now
                    )
                )
            except Exception:
                self._clear_learning()

    def _clear_learning(self):
        self._learned_room = []
        self._learned_prediction = self._empty_prediction.withholding(
            "storageUnavailable"
        )
        self.prediction = self._learned_prediction

    def storage_failed(self, message):
        self.error = message
        self._clear_learning()

    def record(self, device_id, state):
        at = self.clock()
        changed_device = device_id != self.device_id
        if changed_device:
            self.device_id = device_id
            self._learned_room = []
        self.connected = state is not None
        self.fresh_observation = state is not None
        self._observation = (
            RoomRow(
                at,
                state.temperature,
                state.target,
                int(state.power),
                state.mode,
                state.heating,
            )
            if state is not None
            else None
        )
        if not self.store or not device_id:
            self.refresh_prediction_state(at)
            return
        signature = (
            None
            if state is None
            else (
                state.power,
                state.mode,
                state.target,
                state.heating,
                state.temperature is None,
            )
        )
        previous = self.last.get(device_id)
        critical = False
        if (
            self._observation is not None
            and not changed_device
            and self._learned_prediction.status != "storageUnavailable"
        ):
            try:
                critical = self._learned_prediction.requires_recording_observation(
                    self._observation
                )
            except Exception:
                self._clear_learning()
        if (
            previous
            and not changed_device
            and not critical
            and signature == previous[1]
            and (state is None or 0 <= at - previous[0] < 60)
        ):
            if changed_device:
                self._refresh_learning(at)
            else:
                self._project_observation(at)
                self.refresh_prediction_state(at)
            return
        try:
            self.store.room(device_id, at, state)
            self.last[device_id] = (at, signature)
            self.error = ""
            self._refresh_learning(at)
        except (OSError, sqlite3.Error, ValueError):
            self.storage_failed("Could not save history. Heater controls still work.")

    def choose_city(self, city):
        if not self.store:
            return False
        if city == self.city:
            return True
        try:
            self.store.select_city(city)
        except (OSError, sqlite3.Error, ValueError):
            self.storage_failed("Could not save the selected city.")
            return False
        self.city = city
        self.generation += 1
        self.next_weather = 0
        self.weather_error = ""
        self._refresh_learning(self.clock())
        return True

    def finish_weather(self, outcome):
        """Publish on the application's main thread after worker I/O completes."""
        if outcome is None:
            return
        generation, city_id, error = outcome
        if (
            generation != self.generation
            or self.city is None
            or city_id != self.city.id
        ):
            return
        if error == "storage":
            self.storage_failed(
                "Could not save weather history. Heater controls still work."
            )
        elif error == "weather":
            first_failure = not self.weather_error
            self.weather_error = "Weather is unavailable; no new reading was saved."
            if first_failure:
                self._refresh_learning(self.clock())
        else:
            self.weather_error = ""
            self._refresh_learning(self.clock())

    async def weather(self):
        if (
            not self.store
            or not self.city
            or self.weather_busy
            or self.clock() < self.next_weather
        ):
            return None
        city, generation = self.city, self.generation
        self.weather_busy = True
        self.next_weather = self.clock() + 900
        try:
            observation = await asyncio.to_thread(self.provider.current, city)
            if generation != self.generation or city.id != self.city.id:
                return None
            try:
                self.store.outdoor(city.id, observation)
            except (sqlite3.Error, OSError):
                return generation, city.id, "storage"
            return generation, city.id, None
        except Exception:
            return generation, city.id, "weather"
        finally:
            self.weather_busy = False

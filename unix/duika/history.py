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
    def __init__(self, store=None, provider=None, clock=time.time):
        self.provider, self.clock = provider or WeatherProvider(), clock
        self.store = store
        self.error = ""
        self.weather_error = ""
        self.last = {}
        self.generation = 0
        self.weather_busy = False
        self.next_weather = 0
        self.city = None
        try:
            self.store = store if store is not None else HistoryStore()
            self.city = self.store.selected_city()
        except (OSError, sqlite3.Error, ValueError, WeatherError):
            self.store = None
            self.error = "History is unavailable. Heater controls still work."

    def record(self, device_id, state):
        if not self.store or not device_id:
            return
        at = self.clock()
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
        if (
            previous
            and signature == previous[1]
            and (state is None or 0 <= at - previous[0] < 60)
        ):
            return
        try:
            self.store.room(device_id, at, state)
            self.last[device_id] = (at, signature)
            self.error = ""
        except (OSError, sqlite3.Error, ValueError):
            self.error = "Could not save history. Heater controls still work."

    def choose_city(self, city):
        if not self.store:
            return False
        try:
            self.store.select_city(city)
        except (OSError, sqlite3.Error, ValueError):
            self.error = "Could not save the selected city."
            return False
        self.city = city
        self.generation += 1
        self.next_weather = 0
        self.weather_error = ""
        return True

    async def weather(self):
        if (
            not self.store
            or not self.city
            or self.weather_busy
            or self.clock() < self.next_weather
        ):
            return
        city, generation = self.city, self.generation
        self.weather_busy = True
        self.next_weather = self.clock() + 900
        try:
            observation = await asyncio.to_thread(self.provider.current, city)
            if generation == self.generation and city.id == self.city.id:
                self.store.outdoor(city.id, observation)
                self.weather_error = ""
        except Exception:
            if generation == self.generation:
                self.weather_error = "Weather is unavailable; no new reading was saved."
        finally:
            self.weather_busy = False

"""Pure observed-interval insights and identifier-free CSV export."""

import csv
import io
import os
import tempfile
from dataclasses import dataclass
from datetime import UTC, date, datetime, time, timedelta
from pathlib import Path

from .history import ROOM_GAP, timestamp


@dataclass(frozen=True)
class DaySummary:
    date: date
    heating_seconds: float
    observed_seconds: float
    duration_seconds: float
    minimum: float | None
    maximum: float | None

    @property
    def coverage(self):
        return (
            self.observed_seconds / self.duration_seconds
            if self.duration_seconds
            else 0
        )


@dataclass(frozen=True)
class Summary:
    heating_seconds: float
    observed_seconds: float
    duration_seconds: float
    minimum: float | None
    maximum: float | None
    warming_rate: float | None
    days: tuple[DaySummary, ...]

    @property
    def coverage(self):
        return (
            self.observed_seconds / self.duration_seconds
            if self.duration_seconds
            else 0
        )


def known(row):
    return row.power == 0 or (row.power == 1 and row.heating in (0, -16, 65, 66, 67))


def heating(row):
    return row.power == 1 and row.heating in (65, 66, 67)


def nearest_observation(rows, at, tolerance):
    def observed_time(row):
        return row.timestamp if hasattr(row, "timestamp") else row[0]

    closest = min(
        rows,
        key=lambda row: (abs(observed_time(row) - at), observed_time(row)),
        default=None,
    )
    return (
        closest
        if closest is not None and abs(observed_time(closest) - at) <= tolerance
        else None
    )


def summarize(room, start, end, zone=None):
    if timestamp(start) > timestamp(end):
        raise ValueError("Invalid summary range")
    rows = sorted(room, key=lambda row: row.timestamp)
    first_day = datetime.fromtimestamp(start, zone).date()
    last_day = datetime.fromtimestamp(end, zone).date()
    days = {}
    day = first_day
    while day <= last_day:
        midnight = datetime.combine(day, time.min, tzinfo=zone).timestamp()
        following = datetime.combine(
            day + timedelta(days=1), time.min, tzinfo=zone
        ).timestamp()
        duration = max(0, min(end, following) - max(start, midnight))
        days[day] = {
            "heating": 0.0,
            "observed": 0.0,
            "duration": duration,
            "temperatures": [],
        }
        day += timedelta(days=1)
    temperatures = []
    for row in rows:
        if start <= row.timestamp <= end and row.temperature is not None:
            temperatures.append(row.temperature)
            days[datetime.fromtimestamp(row.timestamp, zone).date()][
                "temperatures"
            ].append(row.temperature)
    observed_seconds = heating_seconds = 0.0
    warming_delta = warming_seconds = run_delta = run_seconds = 0.0
    for left, right in zip(rows, rows[1:]):
        elapsed = right.timestamp - left.timestamp
        continuous = 0 < elapsed <= ROOM_GAP
        if continuous and known(left) and known(right):
            cursor, until = max(start, left.timestamp), min(end, right.timestamp)
            while cursor < until:
                date = datetime.fromtimestamp(cursor, zone).date()
                midnight = datetime.combine(
                    date + timedelta(days=1), time.min, tzinfo=zone
                ).timestamp()
                piece_end = min(until, midnight)
                seconds = piece_end - cursor
                days[date]["observed"] += seconds
                observed_seconds += seconds
                if heating(left):
                    days[date]["heating"] += seconds
                    heating_seconds += seconds
                cursor = piece_end
        whole_heating = (
            continuous
            and known(right)
            and heating(left)
            and start <= left.timestamp
            and right.timestamp <= end
            and left.temperature is not None
            and right.temperature is not None
        )
        if whole_heating:
            run_seconds += elapsed
            run_delta += right.temperature - left.temperature
        else:
            if run_seconds >= 300:
                warming_seconds += run_seconds
                warming_delta += run_delta
            run_seconds = run_delta = 0.0
    if run_seconds >= 300:
        warming_seconds += run_seconds
        warming_delta += run_delta
    daily = tuple(
        DaySummary(
            date,
            values["heating"],
            values["observed"],
            values["duration"],
            min(values["temperatures"], default=None),
            max(values["temperatures"], default=None),
        )
        for date, values in days.items()
        if values["duration"] or values["temperatures"]
    )
    return Summary(
        heating_seconds,
        observed_seconds,
        end - start,
        min(temperatures, default=None),
        max(temperatures, default=None),
        warming_delta / (warming_seconds / 3600) if warming_seconds else None,
        daily,
    )


def csv_data(room, outdoor):
    output = io.StringIO(newline="")
    writer = csv.writer(output, lineterminator="\r\n")
    writer.writerow(
        (
            "timestamp_utc",
            "source",
            "room_c",
            "target_c",
            "active_target_c",
            "outdoor_c",
            "power_on",
            "mode",
            "heating_status",
        )
    )
    merged = [(row.timestamp, 0, row) for row in room] + [
        (row[0], 1, row) for row in outdoor
    ]
    for at, source, row in sorted(merged, key=lambda entry: (entry[0], entry[1])):
        observed = (
            datetime.fromtimestamp(at, UTC)
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z")
        )
        if source == 0:
            writer.writerow(
                (
                    observed,
                    "heater",
                    row.temperature,
                    row.target,
                    row.active_target,
                    None,
                    int(row.power) if row.power is not None else None,
                    row.mode,
                    row.heating,
                )
            )
        else:
            writer.writerow(
                (observed, "weather", None, None, None, row[1], None, None, None)
            )
    return output.getvalue().encode("utf-8")


def write_csv(path, data):
    path = Path(path)
    descriptor, temporary = tempfile.mkstemp(prefix=".duika-csv-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)

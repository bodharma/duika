import csv
import io
import tempfile
import unittest
from datetime import UTC, datetime
from pathlib import Path
from unittest.mock import patch
from zoneinfo import ZoneInfo

from duika.analysis import csv_data, nearest_observation, summarize, write_csv
from duika.history import RoomRow

BASE = 1_800_000_000


def row(at, temperature=20, power=1, heating=65, target=22, mode=0):
    return RoomRow(at, temperature, target, power, mode, heating)


class AnalysisTests(unittest.TestCase):
    def test_known_endpoint_durations_are_clipped_but_no_last_extension(self):
        result = summarize(
            [row(BASE), row(BASE + 60), row(BASE + 120, heating=-16)],
            BASE + 30,
            BASE + 300,
            UTC,
        )
        self.assertEqual(result.heating_seconds, 90)
        self.assertEqual(result.observed_seconds, 90)
        self.assertAlmostEqual(result.coverage, 90 / 270)
        self.assertEqual(result.minimum, 20)
        self.assertEqual(result.maximum, 20)

    def test_unknown_endpoints_and_long_gaps_do_not_count(self):
        readings = [
            row(BASE),
            row(BASE + 60, heating=None),
            row(BASE + 120, power=0, heating=None),
            row(BASE + 180, power=0, heating=None),
            row(BASE + 300),
        ]
        result = summarize(readings, BASE, BASE + 360, UTC)
        self.assertEqual(result.observed_seconds, 60)
        self.assertEqual(result.heating_seconds, 0)
        self.assertIsNone(result.warming_rate)

    def test_missing_temperature_does_not_erase_known_heating_duration(self):
        result = summarize(
            [row(BASE, None), row(BASE + 60, None)], BASE, BASE + 60, UTC
        )
        self.assertEqual(result.heating_seconds, 60)
        self.assertEqual(result.observed_seconds, 60)
        self.assertIsNone(result.minimum)
        self.assertIsNone(result.warming_rate)

    def test_negative_warming_is_weighted_across_qualifying_runs(self):
        readings = [row(BASE + i * 60, 20 - i / 5) for i in range(6)]
        readings += [row(BASE + 1000 + i * 60, 20 + i / 5) for i in range(11)]
        result = summarize(readings, BASE, BASE + 2000, UTC)
        self.assertAlmostEqual(result.warming_rate, 1 / (900 / 3600))
        negative = summarize(readings[:6], BASE, BASE + 300, UTC)
        self.assertAlmostEqual(negative.warming_rate, -12)

    def test_short_runs_missing_values_and_partial_range_edges_do_not_invent_warming(
        self,
    ):
        readings = [row(BASE + i * 60, 20 + i / 5) for i in range(6)]
        self.assertIsNone(summarize(readings, BASE + 30, BASE + 300, UTC).warming_rate)
        self.assertEqual(
            summarize(readings, BASE + 30, BASE + 300, UTC).heating_seconds, 270
        )
        readings[2] = row(BASE + 120, None)
        self.assertIsNone(summarize(readings, BASE, BASE + 300, UTC).warming_rate)
        self.assertIsNone(summarize(readings[:2], BASE, BASE + 60, UTC).warming_rate)

    def test_days_split_at_local_midnight_with_dst_lengths(self):
        zone = ZoneInfo("America/New_York")
        start = datetime(2026, 3, 8, 0, tzinfo=zone).timestamp()
        end = datetime(2026, 3, 9, 0, tzinfo=zone).timestamp()
        readings = [row(at) for at in range(int(start), int(end) + 1, 60)]
        result = summarize(readings, start, end, zone)
        first = next(day for day in result.days if str(day.date) == "2026-03-08")
        self.assertEqual(first.duration_seconds, 23 * 3600)
        self.assertEqual(first.heating_seconds, 23 * 3600)
        self.assertEqual(first.coverage, 1)
        left = datetime(2026, 11, 1, 23, 59, 30, tzinfo=zone).timestamp()
        split = summarize([row(left), row(left + 60)], left, left + 60, zone)
        self.assertEqual([day.heating_seconds for day in split.days], [30, 30])
        fall_start = datetime(2026, 11, 1, 0, tzinfo=zone).timestamp()
        fall_end = datetime(2026, 11, 2, 0, tzinfo=zone).timestamp()
        fall = summarize([], fall_start, fall_end, zone)
        self.assertEqual(fall.days[0].duration_seconds, 25 * 3600)

    def test_nearest_includes_missing_values_and_rejects_distant_rows(self):
        readings = [row(BASE), row(BASE + 60, None)]
        self.assertIs(nearest_observation(readings, BASE + 59, 45), readings[1])
        self.assertIs(nearest_observation(readings, BASE + 30, 45), readings[0])
        self.assertIsNone(nearest_observation(readings, BASE + 106, 45))
        weather = [(BASE, None), (BASE + 900, 7)]
        self.assertEqual(nearest_observation(weather, BASE + 675, 675), weather[1])
        self.assertIsNone(nearest_observation(weather, BASE + 1576, 675))


class CSVTests(unittest.TestCase):
    def test_exact_columns_order_missing_values_and_active_target(self):
        data = csv_data([row(BASE + 1, None, power=0), row(BASE, 21)], [(BASE, -3)])
        self.assertTrue(data.endswith(b"\r\n"))
        self.assertNotIn(b"\n", data.replace(b"\r\n", b""))
        rows = list(csv.reader(io.StringIO(data.decode())))
        self.assertEqual(
            rows[0],
            [
                "timestamp_utc",
                "source",
                "room_c",
                "target_c",
                "active_target_c",
                "outdoor_c",
                "power_on",
                "mode",
                "heating_status",
            ],
        )
        self.assertEqual(
            [item[1] for item in rows[1:]], ["heater", "weather", "heater"]
        )
        self.assertEqual(
            rows[1][0],
            datetime.fromtimestamp(BASE, UTC)
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z"),
        )
        self.assertEqual(rows[1][2:], ["21", "22", "22", "", "1", "0", "65"])
        self.assertEqual(rows[2][2:], ["", "", "", "-3", "", "", ""])
        self.assertEqual(rows[3][2:6], ["", "22", "", ""])
        self.assertTrue(all(len(item) == 9 for item in rows))
        self.assertNotIn(b"synthetic", data)

    def test_non_auto_or_unknown_state_has_no_active_target(self):
        rows = list(
            csv.reader(
                io.StringIO(
                    csv_data(
                        [row(BASE, mode=66), row(BASE + 1, power=None)], []
                    ).decode()
                )
            )
        )
        self.assertEqual([item[4] for item in rows[1:]], ["", ""])
        self.assertEqual(rows[2][6], "")

    def test_atomic_save_preserves_old_file_on_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "synthetic.csv"
            path.write_bytes(b"original")
            with (
                patch(
                    "duika.analysis.os.replace",
                    side_effect=OSError("synthetic failure"),
                ),
                self.assertRaises(OSError),
            ):
                write_csv(path, b"new")
            self.assertEqual(path.read_bytes(), b"original")
            self.assertEqual(list(Path(directory).iterdir()), [path])
            write_csv(path, b"new")
            self.assertEqual(path.read_bytes(), b"new")

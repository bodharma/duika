import json
import math
import signal
import time
from contextlib import contextmanager
from unittest.mock import patch
import unittest
from dataclasses import FrozenInstanceError, replace
from pathlib import Path

from duika.history import RoomRow
from duika.prediction import (
    HeatingAlert,
    HeatingPrediction,
    HeatingPredictionStatus,
    HeatingValidation,
    predict,
)

FIXTURE = Path(__file__).resolve().parents[2] / "Tests/Fixtures/heating-prediction.json"
DAY = 86400
S = HeatingPredictionStatus


def load():
    return json.loads(FIXTURE.read_text())


def sample(scenario, seconds, value, on=True):
    return RoomRow(seconds, value, scenario["target"], int(on), 0, 65)


def profile(scenario, start, knots, minutes):
    def value(minute):
        right = next((i for i, k in enumerate(knots) if k[0] >= minute), len(knots) - 1)
        a, b = knots[max(0, right - 1)], knots[right]
        fraction = 0 if b[0] == a[0] else (minute - a[0]) / (b[0] - a[0])
        return a[1] + (b[1] - a[1]) * fraction

    return [sample(scenario, start - 60, knots[0][1], on=False)] + [
        sample(scenario, start + minute * 60, value(minute))
        for minute in range(minutes + 1)
    ]


def rows(fixture, scenario, live=True):
    epoch, result = fixture["epoch"], []
    for index in range(scenario["completedSessions"]):
        start = epoch + index * scenario["spacingSeconds"]
        minutes = int(scenario["knots"][-1][0])
        result += profile(scenario, start, scenario["knots"], minutes)
        result.append(
            sample(
                scenario, start + (minutes + 1) * 60, scenario["knots"][-1][1], on=False
            )
        )
    if live:
        start = epoch + scenario["completedSessions"] * scenario["spacingSeconds"]
        result += profile(
            scenario, start, scenario["liveKnots"], scenario["liveMinutes"]
        )
    return result


def now_of(fixture, scenario):
    return (
        fixture["epoch"]
        + scenario["completedSessions"] * scenario["spacingSeconds"]
        + scenario["liveMinutes"] * 60
    )


class CriticalRecordingTests(unittest.TestCase):
    def context(self, minutes, knots):
        fixture = load()
        scenario = dict(fixture["scenarios"][0], liveMinutes=minutes, liveKnots=knots)
        at = now_of(fixture, scenario)
        return predict(rows(fixture, scenario), (), at), at, scenario

    def test_first_passage_is_recorded_even_before_five_minutes(self):
        result, at, scenario = self.context(4, [[0, 20], [4, 20.8]])
        crossing = sample(scenario, at + 15, 21.5)
        with patch("duika.prediction._validate", side_effect=AssertionError("refit")):
            self.assertTrue(result.requires_recording_observation(crossing))
            result = result.updating_observation(crossing, crossing.timestamp)
            self.assertFalse(
                result.requires_recording_observation(sample(scenario, at + 30, 20.9))
            )
            self.assertFalse(
                result.requires_recording_observation(sample(scenario, at + 60, 21.5))
            )

    def test_only_first_accepted_fifteen_minute_checkpoint_is_critical(self):
        result, at, scenario = self.context(14, [[0, 20], [14, 20]])
        before = sample(scenario, at + 15, 20)
        checkpoint = sample(scenario, at + 60, 20)
        self.assertFalse(result.requires_recording_observation(before))
        result = result.updating_observation(before, before.timestamp)
        self.assertTrue(result.requires_recording_observation(checkpoint))
        result = result.updating_observation(checkpoint, checkpoint.timestamp)
        self.assertFalse(
            result.requires_recording_observation(sample(scenario, at + 75, 20.6))
        )
        for changed in (
            replace(checkpoint, timestamp=at + 200),
            replace(checkpoint, temperature=None),
            replace(checkpoint, power=0),
            replace(checkpoint, target=23),
        ):
            self.assertFalse(result.requires_recording_observation(changed))

    def test_checkpoint_is_kept_when_an_observed_run_started_close_to_target(self):
        result, at, scenario = self.context(14, [[0, 21.1], [14, 21]])
        self.assertFalse(
            result.requires_recording_observation(sample(scenario, at + 15, 21.5))
        )
        self.assertTrue(
            result.requires_recording_observation(sample(scenario, at + 60, 20.9))
        )


class GoldenTests(unittest.TestCase):
    def test_shared_golden_scenarios(self):
        fixture = load()
        for scenario in fixture["scenarios"]:
            name, expected = scenario["name"], scenario["expected"]
            result = predict(rows(fixture, scenario), (), now_of(fixture, scenario))
            validation = result.validation
            with self.subTest(name):
                self.assertEqual(validation.completed_sessions, expected["completed"])
                self.assertEqual(validation.evaluated_sessions, expected["evaluated"])
                self.assertEqual(validation.eligible_sessions, expected["eligible"])
                self.assertAlmostEqual(
                    validation.paired_coverage, expected["pairedCoverage"], 6
                )
                self.assertEqual(validation.enabled, expected["etaEnabled"])
                self.assertEqual(result.lower_minutes, expected.get("lowerMinutes"))
                self.assertEqual(result.upper_minutes, expected.get("upperMinutes"))
                self.assertEqual(result.median_seconds, expected.get("medianSeconds"))
                if "maeMinutes" in expected:
                    self.assertAlmostEqual(
                        validation.model_mae / 60, expected["maeMinutes"], 6
                    )
                    self.assertAlmostEqual(
                        validation.baseline_mae / 60, expected["baselineMaeMinutes"], 6
                    )
                self.assertEqual(result.alert is not None, expected["alert"])
                if "alertEvaluated" in expected:
                    self.assertEqual(
                        result.alert_evaluated_runs, expected["alertEvaluated"]
                    )
                    self.assertEqual(
                        result.historical_alert_rate, expected["alertRate"]
                    )
                    self.assertEqual(result.alert.actual_rise, expected["actualRise"])
                    self.assertEqual(result.alert.typical_rise, expected["typicalRise"])
                    self.assertEqual(result.alert.comparisons, expected["comparisons"])

    def test_no_better_baseline_and_insufficient_history_withhold(self):
        fixture = load()
        linear, short = fixture["scenarios"][1], fixture["scenarios"][2]
        result = predict(rows(fixture, linear), (), now_of(fixture, linear))
        self.assertEqual(result.status, S.VALIDATION_FAILED)
        self.assertLess(result.validation.baseline_mae, result.validation.model_mae)
        result = predict(rows(fixture, short), (), now_of(fixture, short))
        self.assertEqual(result.status, S.LEARNING)
        self.assertIsNone(result.lower_minutes)


class Base(unittest.TestCase):
    def setUp(self):
        self.f = load()
        self.s = self.f["scenarios"][0]
        self.rows = rows(self.f, self.s)
        self.now = now_of(self.f, self.s)

    def run_for(self, edited, now=None, **options):
        return predict(edited, (), self.now if now is None else now, **options)


class SafetyTests(Base):
    def test_future_rows_and_live_completion_never_train(self):
        shifted = [replace(r, timestamp=r.timestamp + 40 * DAY) for r in self.rows]
        self.assertEqual(
            self.run_for(self.rows + shifted).validation.completed_sessions, 6
        )
        live_start = self.f["epoch"] + 6 * DAY
        extended = self.rows + [
            RoomRow(live_start + m * 60, 21.5, 22, 1, 0, 65) for m in range(11, 31)
        ]
        result = self.run_for(extended, self.now + 20 * 60)
        self.assertEqual(result.validation.completed_sessions, 6)

    def test_invalid_latest_temperature_or_state_is_unknown(self):
        for value in (math.nan, math.inf, -51, 101, "21", True, None):
            with self.subTest(value=value):
                edited = self.rows[:-1] + [replace(self.rows[-1], temperature=value)]
                self.assertEqual(self.run_for(edited).status, S.UNKNOWN)
        for change in (
            {"power": None},
            {"heating": 999},
            {"heating": None},
            {"mode": None},
        ):
            with self.subTest(change=change):
                edited = self.rows[:-1] + [replace(self.rows[-1], **change)]
                self.assertEqual(self.run_for(edited).status, S.UNKNOWN)

    def test_surfaces_can_suppress_disconnected_restart_and_stale(self):
        self.assertEqual(self.run_for(self.rows, connected=False).status, S.OFFLINE)
        self.assertEqual(
            self.run_for(self.rows, fresh_observation=False).status, S.FRESH_OBSERVATION
        )
        self.assertEqual(self.run_for(self.rows, self.now + 90).status, S.AVAILABLE)
        stale = self.run_for(self.rows, self.now + 90.01)
        self.assertEqual(stale.status, S.STALE)
        self.assertIsNone(stale.lower_minutes)
        self.assertIsNone(stale.alert)
        self.assertEqual(self.run_for([]).status, S.STALE)

    def test_observed_starts_gaps_unknown_state_and_duplicate_times(self):
        self.assertEqual(
            self.run_for(
                [r for r in self.rows if r.power]
            ).validation.completed_sessions,
            0,
        )
        epoch = self.f["epoch"]
        for offset, count in ((30, 6), (31, 5)):
            edited = [
                replace(r, timestamp=r.timestamp + offset)
                if r.timestamp == epoch + 300
                else r
                for r in self.rows
            ]
            self.assertEqual(self.run_for(edited).validation.completed_sessions, count)
        for replacement in (
            replace(self.rows[6], heating=999),
            replace(
                self.rows[6],
                power=None,
                temperature=None,
                target=None,
                mode=None,
                heating=None,
            ),
            replace(self.rows[6], timestamp=self.rows[5].timestamp),
        ):
            edited = list(self.rows)
            edited[6] = replacement
            self.assertEqual(self.run_for(edited).validation.completed_sessions, 5)
        live_off = self.f["epoch"] + 6 * DAY - 60
        unobserved = [r for r in self.rows if r.timestamp != live_off]
        self.assertEqual(self.run_for(unobserved).status, S.AVAILABLE)

    def test_tenths_and_target_bounds(self):
        last = self.rows[-1]

        def status(**change):
            return self.run_for(self.rows[:-1] + [replace(last, **change)]).status

        self.assertEqual(status(temperature=21.04), S.AVAILABLE)
        self.assertEqual(status(temperature=21.05), S.NEAR_TARGET)
        for value in (math.nan, math.inf, -1e308, 1e308, 0.99, 37.01, True):
            with self.subTest(target=value):
                self.assertEqual(status(target=value), S.UNKNOWN)
        self.assertEqual(status(temperature=-50), S.INSUFFICIENT_ANALOGUES)
        self.assertEqual(status(temperature=100), S.NEAR_TARGET)
        self.assertEqual(status(power=0), S.OFF)
        self.assertEqual(status(mode=-127), S.NON_AUTO)

    def test_input_is_not_mutated_and_order_does_not_matter(self):
        shuffled = list(reversed(self.rows))
        snapshot = list(shuffled)
        self.assertEqual(self.run_for(shuffled), self.run_for(self.rows))
        self.assertEqual(shuffled, snapshot)
        with self.assertRaises(FrozenInstanceError):
            self.run_for(self.rows).status = S.OFF


class WeatherTests(Base):
    def test_weather_filters_only_fresh_past_observations(self):
        epoch = self.f["epoch"]
        for count in (2, 3, 6):
            weather = [
                (epoch + i * DAY + 600, 5 if i < count else 20) for i in range(6)
            ]
            weather.append((self.now, 8))
            result = predict(self.rows, weather, self.now)
            self.assertEqual(result.weather_used, count >= 3)
            self.assertEqual(result.analogue_count, count if count >= 3 else 6)
        past = [(epoch + i * DAY + 600, 5) for i in range(6)]
        for age, used in ((1350, True), (1350.01, False), (-1, False)):
            result = predict(self.rows, past + [(self.now - age, 5)], self.now)
            self.assertEqual(result.weather_used, used)
        bad = past + [(self.now, math.nan), (math.inf, 5)]
        self.assertFalse(predict(self.rows, bad, self.now).weather_used)


class AlertTests(unittest.TestCase):
    def setUp(self):
        self.f = load()
        self.s = self.f["scenarios"][3]
        self.rows = rows(self.f, self.s)
        self.now = now_of(self.f, self.s)
        self.start = self.f["epoch"] + 10 * DAY

    def test_alert_is_independent_stable_and_needs_observed_start_and_heating(self):
        self.assertIsNone(predict(self.rows, (), self.now - 60).alert)
        for fan_minutes, enabled in ((3, True), (4, False)):
            edited = [
                replace(r, heating=0)
                if 0 <= r.timestamp - self.start < fan_minutes * 60
                else r
                for r in self.rows
            ]
            result = predict(edited, (), self.now)
            self.assertEqual(result.alert is not None, enabled)
            self.assertFalse(result.validation.enabled)
        unobserved = [r for r in self.rows if r.timestamp != self.start - 60]
        self.assertIsNone(predict(unobserved, (), self.now).alert)
        extension = [
            replace(
                self.rows[-1],
                timestamp=self.start + m * 60,
                temperature=20 + (m - 15) / 10,
            )
            for m in range(16, 31)
        ]
        done = predict(self.rows + extension, (), self.start + 1800)
        self.assertEqual(done.status, S.NEAR_TARGET)
        self.assertIsNotNone(done.alert)
        self.assertEqual(done.validation.completed_sessions, 10)
        off = replace(extension[-1], timestamp=self.start + 1860, power=0)
        self.assertIsNone(
            predict(self.rows + extension + [off], (), off.timestamp).alert
        )
        gone = replace(
            off, power=None, temperature=None, target=None, mode=None, heating=None
        )
        self.assertIsNone(
            predict(self.rows + extension + [gone], (), gone.timestamp).alert
        )

    def test_high_retrospective_alert_frequency_blocks_the_live_alert(self):
        epoch, prototype = self.f["epoch"], self.rows[0]
        rows_ = [r for r in self.rows if r.timestamp < epoch + 9 * DAY]
        for index in range(9, 12):
            start = epoch + index * DAY
            rows_.append(replace(prototype, timestamp=start - 60, power=0))
            for minute in range(0, (15 if index == 11 else 30) + 1):
                if index == 11:
                    value = 20 - minute / 30
                else:
                    value = 20 if minute <= 15 else 20 + (minute - 15) / 10
                rows_.append(
                    replace(
                        prototype,
                        timestamp=start + minute * 60,
                        temperature=value,
                        power=1,
                    )
                )
            if index < 11:
                rows_.append(replace(prototype, timestamp=start + 1860, power=0))
        result = predict(rows_, (), rows_[-1].timestamp)
        self.assertGreater(result.historical_alert_rate, 0.2)
        self.assertIsNone(result.alert)


class ContractTests(unittest.TestCase):
    def test_status_raw_values_and_messages_match_swift(self):
        raw = (
            "available offline freshObservation stale off nonAuto unknown nearTarget learning "
            "insufficientAnalogues validationFailed excessiveDuration storageUnavailable"
        ).split()
        self.assertEqual([s.value for s in S], raw)
        self.assertEqual(S.NON_AUTO, "nonAuto")
        self.assertEqual(S.OFF.message, "Heater is off.")
        self.assertEqual(
            S.STORAGE_UNAVAILABLE.message, "Heating history is unavailable."
        )
        self.assertEqual(
            S.VALIDATION_FAILED.message,
            "Local validation has not passed every accuracy and coverage check.",
        )
        self.assertEqual(
            S.NEAR_TARGET.message, "Auto target reached or less than 1 °C remaining."
        )
        self.assertEqual(
            HeatingPrediction(
                validation=HeatingValidation(completed_sessions=4)
            ).message,
            "Learning: 4/6 completed heat-ups.",
        )
        self.assertEqual(
            HeatingAlert(0, 0, 0, 0).message,
            "Warming is slower than comparable past sessions. Cause unknown.",
        )

    def test_withholding_clears_estimate_and_alert_but_keeps_validation(self):
        fixture = load()
        scenario = fixture["scenarios"][3]
        full = predict(rows(fixture, scenario), (), now_of(fixture, scenario))
        self.assertIsNotNone(full.alert)
        held = full.withholding(S.STORAGE_UNAVAILABLE)
        self.assertEqual(held.status, S.STORAGE_UNAVAILABLE)
        self.assertEqual(held.message, S.STORAGE_UNAVAILABLE.message)
        self.assertIsNone(held.alert)
        self.assertIsNone(held.lower_minutes)
        self.assertEqual(held.validation, full.validation)
        self.assertIsInstance(held.validation, HeatingValidation)
        self.assertIsInstance(HeatingPrediction(), HeatingPrediction)

    def test_thirty_days_of_minute_rows_and_sixty_sessions_are_bounded(self):
        fixture = load()
        source = fixture["scenarios"][0]
        scenario = {**source, "completedSessions": 60, "spacingSeconds": 39_600}
        profiles, now = rows(fixture, scenario), now_of(fixture, scenario)
        by_time = {r.timestamp: r for r in profiles}
        for minute in range(0, 43_201):
            at = now - minute * 60
            by_time.setdefault(at, replace(profiles[0], timestamp=at, power=0))
        began = time.perf_counter()
        result = predict(list(by_time.values()), (), now)
        elapsed = time.perf_counter() - began
        self.assertEqual(result.validation.completed_sessions, 60)
        self.assertEqual(result.validation.evaluated_sessions, 57)
        self.assertEqual(result.status, S.AVAILABLE)
        self.assertLess(elapsed, 5)
        print(
            f"\nSynthetic prediction benchmark: {len(by_time)} rows, 60 sessions, {elapsed:.3f}s"
        )


@contextmanager
def deadline(seconds):
    """Fail instead of hanging if a quadratic rescan regresses."""

    def expired(*_):
        raise AssertionError(f"exceeded {seconds}s ceiling")

    if not hasattr(signal, "setitimer"):
        yield
        return
    previous = signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, seconds)
    try:
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def closed_run(start, points, *, target=22, heating=65):
    """Observed-start run (off row before and after) from (seconds, room) points."""
    first, last = points[0][1], points[-1][1]
    result = [RoomRow(start - 60, first, target, 0, 0, heating)]
    result += [RoomRow(start + at, room, target, 1, 0, heating) for at, room in points]
    result.append(RoomRow(start + points[-1][0] + 60, last, target, 0, 0, heating))
    return result


class FirstPassageTests(unittest.TestCase):
    def completed(self, points):
        rows_ = closed_run(1_000_000, points)
        return predict(rows_, (), rows_[-1].timestamp).validation.completed_sessions

    def test_completion_needs_first_near_target_passage_at_300_seconds(self):
        slow = [(0, 20), (60, 20.2), (120, 20.4), (180, 20.6), (240, 20.8)]
        self.assertEqual(self.completed(slow + [(299, 21.5), (359, 21.5)]), 0)
        self.assertEqual(self.completed(slow + [(300, 21.5), (360, 21.5)]), 1)

    def test_early_hit_then_cooling_and_reentry_is_excluded_entirely(self):
        points = [(0, 20), (60, 21), (120, 21.5), (180, 21.0), (240, 20.8)]
        points += [(300, 20.9), (360, 21.0), (420, 21.2), (480, 21.4), (540, 21.5)]
        points += [(600, 21.5), (660, 21.5)]
        self.assertEqual(self.completed(points), 0)

    def test_long_completion_then_many_interruptions_stays_fast(self):
        start, rows_ = 1_700_000_000, []
        rows_.append(RoomRow(start - 60, 15, 22, 0, 0, 65))
        minutes = 14 * 1440
        for minute in range(minutes + 1):
            room = 15 + 6.5 * minute / minutes
            rows_.append(RoomRow(start + minute * 60, room, 22, 1, 0, 65))
        at = start + (minutes + 1) * 60
        rows_.append(RoomRow(at, 21.6, 22, 0, 0, 65))
        for minute in range(16 * 1440 - 120):
            on = minute % 2 == 1
            rows_.append(RoomRow(at + (minute + 1) * 60, 20.0, 22, int(on), 0, 65))
        now = rows_[-1].timestamp
        began = time.perf_counter()
        with deadline(5):
            result = predict(rows_, (), now)
        elapsed = time.perf_counter() - began
        self.assertEqual(result.validation.completed_sessions, 1)
        self.assertLess(elapsed, 2)
        print(f"\nLong-run stress benchmark: {len(rows_)} rows, {elapsed:.3f}s")


class AlertContractTests(unittest.TestCase):
    def setUp(self):
        self.f = load()
        self.s = self.f["scenarios"][3]
        self.rows = rows(self.f, self.s)
        self.now = now_of(self.f, self.s)

    def weather(self, count, current=5.0):
        epoch = self.f["epoch"]
        series = [(epoch + i * DAY + 600, 5.0) for i in range(count)]
        return series + [(self.now - 60, current)]

    def test_alert_weather_is_attributed_separately_from_eta_weather(self):
        plain = predict(self.rows, (), self.now)
        self.assertFalse(plain.alert.weather_used)
        used = predict(self.rows, self.weather(11), self.now)
        self.assertTrue(used.alert.weather_used)
        self.assertFalse(used.weather_used)
        self.assertEqual(used.analogue_count, 0)
        sparse = predict(self.rows, self.weather(3), self.now)
        self.assertFalse(sparse.alert.weather_used)

    def test_withholding_clears_current_match_annotations(self):
        fixture = load()
        scenario = fixture["scenarios"][0]
        epoch = fixture["epoch"]
        weather = [(epoch + i * DAY + 600, 5.0) for i in range(6)]
        now = now_of(fixture, scenario)
        weather.append((now, 8.0))
        full = predict(rows(fixture, scenario), weather, now)
        self.assertEqual((full.analogue_count, full.weather_used), (6, True))
        held = full.withholding(S.OFFLINE)
        self.assertEqual((held.analogue_count, held.weather_used), (0, False))
        self.assertEqual(held.validation, full.validation)

    def test_full_fifteen_minute_outcomes_are_reference_labels(self):
        # Five early-crossing references still label the live run's comparison.
        slow = [(m * 60, 20 + min(m, 15) / 15 + max(0, m - 15) / 30) for m in range(31)]
        fast = [
            (m * 60, min(21.5, 20 + m * 0.15) + (0.3 if m > 10 else 0))
            for m in range(17)
        ]
        rows_, day = [], 1_700_000_000
        for index, points in enumerate([slow] + [fast] * 5 + [slow] * 6):
            rows_ += closed_run(day + index * DAY, points)
        live_start = day + 12 * DAY
        live = [(m * 60, 20 + m * 0.2 / 15) for m in range(16)]
        rows_ += closed_run(live_start, live)[:-1]
        result = predict(rows_, (), live_start + 15 * 60)
        self.assertEqual(result.validation.completed_sessions, 12)
        self.assertGreaterEqual(result.alert_evaluated_runs, 5)
        self.assertLessEqual(result.historical_alert_rate, 0.2)
        self.assertIsNotNone(result.alert)
        self.assertEqual(result.alert.comparisons, 12)
        self.assertEqual(result.alert.typical_rise, 1.0)


class ProjectionTests(unittest.TestCase):
    def setUp(self):
        self.f = load()
        self.s = self.f["scenarios"][0]
        self.rows = rows(self.f, self.s)
        self.now = now_of(self.f, self.s)
        self.base = predict(self.rows, (), self.now)
        self.last = self.rows[-1]

    def reading(self, seconds, room, **change):
        return replace(
            self.last,
            timestamp=self.last.timestamp + seconds,
            temperature=room,
            **change,
        )

    def project(self, seconds, room, base=None, **change):
        reading = self.reading(seconds, room, **change)
        return (base or self.base).updating_observation(reading, reading.timestamp)

    def test_fresh_poll_keeps_estimate_without_refitting(self):
        with (
            patch("duika.prediction._validate", side_effect=AssertionError("refit")),
            patch("duika.prediction._alert_check", return_value=None) as check,
        ):
            result = self.project(15, 21.0)
        self.assertEqual(result.status, S.AVAILABLE)
        self.assertEqual((result.lower_minutes, result.upper_minutes), (15, 25))
        self.assertIs(result.validation, self.base.validation)
        self.assertLessEqual(check.call_count, 1)
        self.assertEqual(result.alert_evaluated_runs, self.base.alert_evaluated_runs)

    def test_crossing_clears_immediately_and_far_again_restores(self):
        near = self.project(15, 21.6)
        self.assertEqual(near.status, S.NEAR_TARGET)
        self.assertIsNone(near.lower_minutes)
        self.assertEqual(near.analogue_count, 0)
        again = self.project(30, 20.9, base=near)
        self.assertEqual(again.status, S.AVAILABLE)
        self.assertEqual((again.lower_minutes, again.upper_minutes), (15, 25))
        self.assertEqual(again.validation.completed_sessions, 6)

    def test_projection_withholds_incompatible_readings_and_gaps(self):
        cases = (
            (15, 21.0, {"target": 23}, S.UNKNOWN),
            (15, 21.0, {"mode": 66}, S.NON_AUTO),
            (15, 21.0, {"power": 0}, S.OFF),
            (15, 21.0, {"power": None}, S.UNKNOWN),
            (15, 21.0, {"heating": 999}, S.UNKNOWN),
            (15, math.nan, {}, S.UNKNOWN),
            (91, 21.0, {}, S.FRESH_OBSERVATION),
            (-1, 21.0, {}, S.FRESH_OBSERVATION),
        )
        for seconds, room, change, status in cases:
            with self.subTest(change=change, seconds=seconds, room=room):
                held = self.project(seconds, room, **change)
                self.assertEqual(held.status, status)
                self.assertIsNone(held.lower_minutes)
                self.assertIsNone(held.alert)
        reading = self.reading(15, 21.0)
        self.assertEqual(
            self.base.updating_observation(reading, reading.timestamp - 1).status,
            S.UNKNOWN,
        )
        self.assertEqual(
            self.base.updating_observation(reading, reading.timestamp + 91).status,
            S.STALE,
        )
        self.assertEqual(
            HeatingPrediction().updating_observation(reading, reading.timestamp).status,
            S.UNKNOWN,
        )

    def test_latest_and_live_run_are_retained_and_live_never_trains(self):
        step = self.base
        for index in range(1, 6):
            step = self.project(15 * index, 21.0 + index / 10, base=step)
        self.assertEqual(step.status, S.NEAR_TARGET)
        self.assertEqual(step.validation.completed_sessions, 6)
        self.assertEqual(step._context.latest.timestamp, self.last.timestamp + 75)
        samples = step._context.live.samples
        self.assertEqual(len(samples), 11 + 5)
        replaced = step.updating_observation(
            replace(step._context.latest, temperature=20.9),
            step._context.latest.timestamp,
        )
        self.assertEqual(len(replaced._context.live.samples), len(samples))
        self.assertEqual(replaced.status, S.AVAILABLE)
        late = step.updating_observation(
            self.reading(0, 21.0), self.last.timestamp + 75
        )
        self.assertEqual(late.status, S.FRESH_OBSERVATION)

    def test_withheld_result_recovers_only_with_a_new_verified_row(self):
        held = self.base.withholding(S.OFF)
        self.assertEqual(held.status, S.OFF)
        self.assertEqual(held._context, self.base._context)
        self.assertEqual(self.project(15, 21.0, base=held).status, S.AVAILABLE)
        self.assertEqual(held.status, S.OFF)

    def test_weather_and_alert_are_projected_from_the_retained_context(self):
        fixture = load()
        scenario = fixture["scenarios"][3]
        built = rows(fixture, scenario)
        now = now_of(fixture, scenario)
        base = predict(built, (), now)
        self.assertIsNotNone(base.alert)
        reading = replace(built[-1], timestamp=now + 15)
        with patch("duika.prediction._validate", side_effect=AssertionError("refit")):
            result = base.updating_observation(reading, reading.timestamp)
        self.assertIsNotNone(result.alert)
        self.assertEqual(result.alert.comparisons, base.alert.comparisons)
        gone = base.updating_observation(replace(reading, power=0), reading.timestamp)
        self.assertIsNone(gone.alert)


if __name__ == "__main__":
    unittest.main()

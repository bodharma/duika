"""Local comparable-session heating estimates and slow-warming checks.

Pure port of Sources/HeaterCore/HeatingPrediction.swift: same thresholds,
tenth-degree quantization, nearest-rank quantiles and walk-forward gate. Inputs
are per-device RoomRow-like rows (timestamp, temperature, target, power, mode,
heating) and per-city outdoor (timestamp, temperature) tuples.

``predict`` fits the history once. The result keeps a private immutable fitted
context so ``updating_observation`` can project a fresh poll (current status,
analogues, ETA and the live alert) without refitting or replaying history.
"""

import math
from bisect import bisect_right
from dataclasses import dataclass, field, replace
from enum import StrEnum

WINDOW = 30 * 86400
ROOM_GAP = 90
WEATHER_AGE = 1350
HEATING = (65, 66, 67)
KNOWN_HEATING = (0, -16, 65, 66, 67)
NEAR = 5  # tenths: within 0.5 C of target
MIN_DEFICIT = 10  # tenths: at least 1 C below target


class HeatingPredictionStatus(StrEnum):
    AVAILABLE = "available"
    OFFLINE = "offline"
    FRESH_OBSERVATION = "freshObservation"
    STALE = "stale"
    OFF = "off"
    NON_AUTO = "nonAuto"
    UNKNOWN = "unknown"
    NEAR_TARGET = "nearTarget"
    LEARNING = "learning"
    INSUFFICIENT_ANALOGUES = "insufficientAnalogues"
    VALIDATION_FAILED = "validationFailed"
    EXCESSIVE_DURATION = "excessiveDuration"
    STORAGE_UNAVAILABLE = "storageUnavailable"

    @property
    def message(self):
        return MESSAGES[self]


S = HeatingPredictionStatus
MESSAGES = {
    S.AVAILABLE: "Based on comparable completed heat-ups near this heater.",
    S.OFFLINE: "Disconnected — heating estimate unavailable.",
    S.FRESH_OBSERVATION: "Waiting for a fresh heater observation.",
    S.STALE: "Latest heater observation is stale.",
    S.OFF: "Heater is off.",
    S.NON_AUTO: "Heating estimates require Auto mode.",
    S.UNKNOWN: "Heater temperature or state is missing or unknown.",
    S.NEAR_TARGET: "Auto target reached or less than 1 °C remaining.",
    S.LEARNING: "Learning from completed heat-ups.",
    S.INSUFFICIENT_ANALOGUES: "Too few comparable heat-ups at this temperature.",
    S.VALIDATION_FAILED: "Local validation has not passed every accuracy and coverage check.",
    S.EXCESSIVE_DURATION: "Comparable heating time exceeds four hours.",
    S.STORAGE_UNAVAILABLE: "Heating history is unavailable.",
}


@dataclass(frozen=True)
class HeatingValidation:
    completed_sessions: int = 0
    evaluated_sessions: int = 0
    eligible_sessions: int = 0
    paired_checkpoints: int = 0
    paired_coverage: float = 0.0
    model_mae: float | None = None  # seconds
    baseline_mae: float | None = None  # seconds
    strict_win_fraction: float = 0.0
    p90_coverage: float = 0.0
    enabled: bool = False


@dataclass(frozen=True)
class HeatingAlert:
    run_start: float
    actual_rise: float
    typical_rise: float
    comparisons: int
    weather_used: bool = False  # the alert's own comparison filter, not the ETA's

    @property
    def message(self):
        return "Warming is slower than comparable past sessions. Cause unknown."


@dataclass(frozen=True)
class _Sample:
    at: float
    room: int
    target: int
    heating: bool

    @property
    def deficit(self):
        return self.target - self.room


@dataclass(frozen=True)
class _Run:
    """Continuous Auto run; the first near-target passage is cached at build."""

    samples: tuple
    observed: bool
    first: int | None = None
    live: bool = False

    @property
    def start(self):
        return self.samples[0].at

    @property
    def deficit(self):
        return self.samples[0].deficit

    @property
    def completion(self):
        # Only the actual first passage counts; an early hit is never retried.
        if self.first is None or self.samples[self.first].at - self.start < 300:
            return None
        return self.first

    @property
    def end(self):
        completion = self.completion
        return self.samples[completion if completion is not None else -1].at

    def appended(self, point):
        first = self.first
        if first is None and point.deficit <= NEAR:
            first = len(self.samples)
        return replace(self, samples=self.samples + (point,), first=first)

    def replaced_last(self, point):
        index = len(self.samples) - 1
        first = None if self.first == index else self.first
        if first is None and point.deficit <= NEAR:
            first = index
        return replace(self, samples=self.samples[:-1] + (point,), first=first)


@dataclass(frozen=True)
class _Context:
    completed: tuple
    live: _Run | None
    latest: object | None
    outdoor: tuple


@dataclass(frozen=True)
class HeatingPrediction:
    status: HeatingPredictionStatus = S.LEARNING
    lower_minutes: int | None = None
    upper_minutes: int | None = None
    median_seconds: float | None = None
    analogue_count: int = 0
    weather_used: bool = False
    validation: HeatingValidation = field(default_factory=HeatingValidation)
    alert_evaluated_runs: int = 0
    historical_alert_rate: float | None = None
    alert: HeatingAlert | None = None
    _context: _Context | None = field(default=None, repr=False, compare=False)

    @property
    def message(self):
        if self.status == S.LEARNING:
            return (
                f"Learning: {self.validation.completed_sessions}/6 completed heat-ups."
            )
        return self.status.message

    def withholding(self, status):
        return replace(
            self,
            status=S(status),
            lower_minutes=None,
            upper_minutes=None,
            median_seconds=None,
            analogue_count=0,
            weather_used=False,
            alert=None,
        )

    def updating_observation(self, reading, now):
        """Project one accepted fresh poll without refitting or replaying history.

        Reuses the fitted validation and alert-replay statistics and recomputes
        only the current status, analogues, ETA and live alert. Incompatible
        readings (gaps, unknown state, target change) are withheld; the caller
        refits on state/target/device changes.
        """
        context = self._context
        if context is None or context.latest is None:
            return self.withholding(S.UNKNOWN)
        previous = context.latest
        if (
            not _number(reading.timestamp)
            or not _number(now)
            or reading.timestamp > now
        ):
            return self.withholding(S.UNKNOWN)
        gap = reading.timestamp - previous.timestamp
        if not 0 <= gap <= ROOM_GAP:
            return self.withholding(S.FRESH_OBSERVATION)
        point, live = _sample(reading), context.live
        if (
            point is not None
            and live is not None
            and live.samples[-1].target == point.target
        ):
            same = live.samples[-1].at == point.at
            live = live.replaced_last(point) if same else live.appended(point)
        else:
            live = None
        projected = replace(context, live=live, latest=reading)
        return _present(self, projected, now, True, True)

    def requires_recording_observation(self, reading):
        """Keep the real first-passage and alert checkpoint across refits/restart."""
        live = self._context.live if self._context is not None else None
        if (
            live is None
            or not live.observed
            or not _number(reading.timestamp)
            or not 0 < reading.timestamp - live.samples[-1].at <= ROOM_GAP
        ):
            return False
        point = _sample(reading)
        if point is None or point.target != live.samples[-1].target:
            return False
        first_passage = (
            live.deficit >= MIN_DEFICIT and live.first is None and point.deficit <= NEAR
        )
        first_checkpoint = (
            live.samples[-1].at - live.start < 900 <= point.at - live.start <= 960
        )
        return first_passage or first_checkpoint


def _number(value):
    return (
        isinstance(value, int | float)
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


def _tenths(value, low, high):
    if not _number(value) or not low <= value <= high:
        return None
    return math.floor(value * 10 + 0.5)


def _known(row):
    return row.power == 0 or (row.power == 1 and row.heating in KNOWN_HEATING)


def _auto(row):
    return row.power == 1 and row.mode == 0


def _sample(row):
    if not (_auto(row) and _known(row)):
        return None
    room, target = _tenths(row.temperature, -50, 100), _tenths(row.target, 1, 37)
    if room is None or target is None:
        return None
    return _Sample(row.timestamp, room, target, row.heating in HEATING)


def _observed_start(prior, point, gap):
    if not (0 < gap <= ROOM_GAP and _known(prior)):
        return False
    if prior.power == 0:
        return True
    if prior.mode is not None and prior.mode != 0:
        return True
    target = _tenths(prior.target, 1, 37)
    return target is not None and target != point.target


def _runs(rows):
    result, active, previous = [], None, None

    def finish(live=False):
        samples, observed, first = active
        result.append(_Run(tuple(samples), observed, first, live))

    for row in rows:
        point = _sample(row)
        if point is None:
            if active:
                finish()
            active = None
        else:
            gap = row.timestamp - previous.timestamp if previous else math.inf
            if active and 0 < gap <= ROOM_GAP and active[0][-1].target == point.target:
                if active[2] is None and point.deficit <= NEAR:
                    active[2] = len(active[0])
                active[0].append(point)
            else:
                if active:
                    finish()
                observed = previous is not None and _observed_start(
                    previous, point, gap
                )
                active = [[point], observed, 0 if point.deficit <= NEAR else None]
        previous = row
    if active:
        finish(live=True)
    return result


def _weather(outdoor, at):
    index = bisect_right(outdoor, at, key=lambda item: item[0])
    if index == 0 or at - outdoor[index - 1][0] > WEATHER_AGE:
        return None
    return outdoor[index - 1][1]


def _quantile(values, percent):
    return sorted(values)[max(0, math.ceil(percent * len(values) / 100) - 1)]


def _analogues(current, sessions, outdoor):
    deficit = current.deficit
    everything, filtered = [], []
    current_weather = _weather(outdoor, current.at)
    for run in sessions:
        if run.deficit < deficit or abs(run.samples[0].target - current.target) > 20:
            continue
        end = run.completion
        if end is None:
            continue
        match = next((p for p in run.samples[: end + 1] if p.deficit <= deficit), None)
        if match is None or abs(match.deficit - deficit) > 3:
            continue
        remaining = run.samples[end].at - match.at
        if remaining <= 0:
            continue
        everything.append(remaining)
        past = _weather(outdoor, match.at)
        if (
            current_weather is not None
            and past is not None
            and abs(current_weather - past) <= 3
        ):
            filtered.append(remaining)
    return (filtered, True) if len(filtered) >= 3 else (everything, False)


def _baseline(sessions):
    seconds = delta = 0.0
    for run in sessions:
        completion = run.completion
        if completion is None:
            continue
        length = rise = 0.0
        prefix = run.samples[: completion + 1]
        for a, b in zip(prefix, prefix[1:]):
            if a.heating:
                length += b.at - a.at
                rise += (b.room - a.room) / 10
            else:
                if length >= 300:
                    seconds, delta = seconds + length, delta + rise
                length = rise = 0.0
        if length >= 300:
            seconds, delta = seconds + length, delta + rise
    if seconds == 0:
        return None
    rate = delta / (seconds / 3600)
    return rate if math.isfinite(rate) and rate > 0 else None


def _validate(sessions, outdoor):
    eligible = evaluated = paired = covered = wins = 0
    model_total = baseline_total = 0.0
    for run in sessions:
        prior = [s for s in sessions if s.end < run.start]
        completion = run.completion
        if len(prior) < 3 or completion is None:
            continue
        rate = _baseline(prior)
        finish = run.samples[completion].at
        model_errors, baseline_errors, has_eligible = [], [], False
        for elapsed in (0, 600, 1200):
            point = next((p for p in run.samples if p.at - run.start >= elapsed), None)
            if (
                point is None
                or point.at - run.start > elapsed + 60
                or point.at >= finish
                or point.deficit < MIN_DEFICIT
            ):
                continue
            has_eligible = True
            values, _ = _analogues(point, prior, outdoor)
            if len(values) < 3 or rate is None:
                continue
            actual = finish - point.at
            model_errors.append(abs(_quantile(values, 50) - actual))
            baseline_errors.append(
                abs((point.deficit - NEAR) / 10 / rate * 3600 - actual)
            )
            paired += 1
            if actual <= _quantile(values, 90):
                covered += 1
        eligible += has_eligible
        if model_errors:
            evaluated += 1
            model = sum(model_errors) / len(model_errors)
            base = sum(baseline_errors) / len(baseline_errors)
            model_total, baseline_total = model_total + model, baseline_total + base
            wins += model < base
    coverage = evaluated / eligible if eligible else 0.0
    model = model_total / evaluated if evaluated else None
    base = baseline_total / evaluated if evaluated else None
    win_rate = wins / evaluated if evaluated else 0.0
    p90 = covered / paired if paired else 0.0
    enabled = (
        len(sessions) >= 6
        and evaluated >= 3
        and coverage >= 0.6
        and win_rate >= 0.6
        and covered * 3 >= paired * 2
        and model is not None
        and base is not None
        and model < base
        and model <= base * 0.8
    )
    return HeatingValidation(
        len(sessions),
        evaluated,
        eligible,
        paired,
        coverage,
        model,
        base,
        win_rate,
        p90,
        enabled,
    )


def _checkpoint(run):
    """15-minute outcome of a run, including readings after its first passage."""
    if not run.observed:
        return None
    samples, start = run.samples, run.start
    heating = 0.0
    for index in range(1, len(samples)):
        if samples[index].at - start >= 900:
            point = samples[index]
            break
        if samples[index - 1].heating:
            heating += samples[index].at - samples[index - 1].at
    else:
        return None
    if point.at - start > 960:
        return None
    if samples[index - 1].heating:
        heating += point.at - samples[index - 1].at
    if heating / (point.at - start) < 0.8:
        return None
    return point, point.room - samples[0].room


def _alert_check(run, prior, outdoor):
    check = _checkpoint(run)
    if check is None or check[0].deficit < MIN_DEFICIT:
        return None
    point, rise = check
    rises, filtered = [], []
    current_weather = _weather(outdoor, point.at)
    for past in prior:
        if (
            abs(past.deficit - run.deficit) > 10
            or abs(past.samples[0].target - run.samples[0].target) > 20
        ):
            continue
        observation = _checkpoint(past)
        if observation is None:
            continue
        rises.append(float(observation[1]))
        old = _weather(outdoor, observation[0].at)
        if (
            current_weather is not None
            and old is not None
            and abs(current_weather - old) <= 3
        ):
            filtered.append(float(observation[1]))
    used = len(filtered) >= 5
    if used:
        rises = filtered
    if len(rises) < 5:
        return None
    typical = int(_quantile(rises, 50))
    greater = sum(1 for value in rises if value > rise)
    warning = greater * 10 >= len(rises) * 9 and typical - rise >= 5
    return warning, rise, typical, len(rises), used


def _present(base, context, now, connected, fresh):
    """Cheap current presentation shared by the fit and the projection."""
    result = replace(
        base,
        status=S.LEARNING,
        lower_minutes=None,
        upper_minutes=None,
        median_seconds=None,
        analogue_count=0,
        weather_used=False,
        alert=None,
        _context=context,
    )
    if not connected:
        return replace(result, status=S.OFFLINE)
    if not fresh:
        return replace(result, status=S.FRESH_OBSERVATION)
    latest = context.latest
    if latest is None or latest.timestamp > now or now - latest.timestamp > ROOM_GAP:
        return replace(result, status=S.STALE)
    if latest.power is None:
        return replace(result, status=S.UNKNOWN)
    if latest.power != 1:
        return replace(result, status=S.OFF)
    if latest.mode is None:
        return replace(result, status=S.UNKNOWN)
    if latest.mode != 0:
        return replace(result, status=S.NON_AUTO)
    current, live = _sample(latest), context.live
    if current is None or live is None:
        return replace(result, status=S.UNKNOWN)
    completed, weather = context.completed, context.outdoor
    rate = result.historical_alert_rate
    if result.alert_evaluated_runs >= 5 and rate is not None and rate <= 0.2:
        check = _alert_check(
            live, [c for c in completed if c.end < live.start], weather
        )
        if check is not None and check[0]:
            alert = HeatingAlert(
                live.start, check[1] / 10, check[2] / 10, check[3], check[4]
            )
            result = replace(result, alert=alert)
    if current.deficit < MIN_DEFICIT:
        return replace(result, status=S.NEAR_TARGET)
    if len(completed) < 6:
        return result
    if not result.validation.enabled:
        return replace(result, status=S.VALIDATION_FAILED)
    values, used = _analogues(current, completed, weather)
    if len(values) < 3:
        return replace(
            result,
            status=S.INSUFFICIENT_ANALOGUES,
            analogue_count=len(values),
            weather_used=used,
        )
    low = math.floor(_quantile(values, 10) / 300) * 5
    high = max(low + 10, math.ceil(_quantile(values, 90) / 300) * 5)
    if high > 240:
        return replace(
            result,
            status=S.EXCESSIVE_DURATION,
            analogue_count=len(values),
            weather_used=used,
        )
    return replace(
        result,
        status=S.AVAILABLE,
        lower_minutes=low,
        upper_minutes=high,
        median_seconds=_quantile(values, 50),
        analogue_count=len(values),
        weather_used=used,
    )


def predict(room, outdoor, now, *, connected=True, fresh_observation=True):
    """Fit the history and estimate time to near the Auto target; never raises on bad rows."""
    rows = sorted(
        (
            r
            for r in room
            if _number(r.timestamp)
            and r.timestamp <= now
            and r.timestamp >= now - WINDOW
        ),
        key=lambda r: r.timestamp,
    )
    weather = tuple(
        sorted(
            (
                (item[0], item[1])
                for item in outdoor
                if _number(item[0]) and item[0] <= now and _number(item[1])
            ),
            key=lambda item: item[0],
        )
    )
    runs = _runs(rows)
    completed = tuple(
        r
        for r in runs
        if not r.live
        and r.observed
        and r.deficit >= MIN_DEFICIT
        and r.completion is not None
    )[-60:]
    validation = _validate(completed, weather)
    evaluated = warned = 0
    for run in runs:
        if run.live:
            continue
        # Skip runs that cannot be alert-evaluated before building any prior list.
        check = _checkpoint(run)
        if check is None or check[0].deficit < MIN_DEFICIT:
            continue
        result = _alert_check(run, [c for c in completed if c.end < run.start], weather)
        if result is not None:
            evaluated += 1
            warned += result[0]
    base = HeatingPrediction(
        validation=validation,
        alert_evaluated_runs=evaluated,
        historical_alert_rate=warned / evaluated if evaluated else None,
    )
    live = runs[-1] if runs and runs[-1].live else None
    context = _Context(completed, live, rows[-1] if rows else None, weather)
    return _present(base, context, now, connected, fresh_observation)

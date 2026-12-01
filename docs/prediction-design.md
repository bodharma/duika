# Local heating predictions · 1.4.0

## Purpose and approach

Estimate time until the sensor **near the heater** reaches within 0.5 °C of
the active Auto target, and flag unusually slow observed warming. This is
advisory, entirely local learning from this heater's history. It sends no heater
commands and makes no diagnosis or energy-savings claim.

Use comparable completed heat-up sessions and their actual remaining times.
This small instance-based model needs no new dependency, GPU or external API.
A fitted thermal regression needs more calibration and assumptions; a language
model adds no useful temperature evidence. Chat, preheat scheduling, autonomous
control, OS notifications and power estimates are outside this change.

## Inputs and session boundaries

Use a separate read-only query for the selected device's last **30 days**,
independent of the chart range. Keep only the latest **60 completed sessions**
for fitting/evaluation. No schema migration, new export columns or history
deletion. Weather inputs belong only to the selected city.

Preserve timestamps for gap checks: adjacent observations must be strictly
increasing and at most **90 seconds** apart. Future rows never train or predict.
Round finite temperatures to integer tenths with `floor(value * 10 + 0.5)`;
reject unbounded/nonfinite values before integer conversion. Auto target must
be 1–37 °C, room temperature -50–100 °C. Unknown sensor/state, off, non-Auto,
target change or a gap breaks an Auto run. Known on-states are -16, 0, 65, 66,
67; only 65/66/67 mean heating. Idle and fan may occur within Auto runs.

A training session needs an observed start: a known off/non-Auto/different-target
sample within 90 seconds before its first Auto sample, and an initial deficit
of at least **1 °C**. Completion is the first sample within **0.5 °C** of target,
at least **300 seconds** after start. Find the actual first crossing before
applying that minimum: an earlier crossing excludes the session, even if it
later cools and re-enters the band. Interrupted sessions are excluded from
training; this creates a successful-session selection bias, disclosed in UI/docs.
Keep full continuous runs for retrospective alert checks, and prefixes through
first completion for prediction training. Never train on the live run, including
its already-completed portion. A run without an observed start can receive a
remaining-time estimate, but cannot train or raise an alert.

## Comparable-session predictor

For a deficit of at least 1 °C, a past completed session is comparable if its
initial deficit is at least the current deficit and its target differs by at
most **2 °C**. Find its first actual sample with deficit <= the current deficit;
require the matched deficit to differ by at most **0.3 °C**. The analogue's
remaining time is completion time minus this sample time, strictly positive.
At least **3** analogues are required. No extrapolation beyond observed deficits.

Optional weather is a filter: use the latest observation at or before the
matched/current timestamp, age <= **1,350 seconds**. If at least 3 analogues have
weather within **3 °C** of the current weather, use those; otherwise use the
unfiltered analogues and explicitly say weather was not used. The same selection
rule is replayed in validation. No future weather observation is consulted.

Use nearest-rank p10/p50/p90 (index `ceil(percent * count / 100) - 1`, lower
median for even counts). Display p10 rounded down and p90 rounded up to **5-minute**
steps, minimum width **10 minutes**, never a precise countdown or confidence
interval. Withhold if the upper bound exceeds **4 hours**. The range is the
spread of observed comparable sessions, not a calibrated probability guarantee.

## Walk-forward accuracy gate

For each completed session, train only on completed sessions ending before its
start, at least 3. Evaluate the actual observations at/just after elapsed 0,
600 and 1,200 seconds (within 60 seconds), before completion, deficit >=1 °C.
Compare predicted p50 remaining seconds against actual remaining time. Baseline
is the existing observed warming-rate rule (continuous heating >=300 seconds,
valid whole endpoints) on the same prior training prefixes. Baseline remaining
time is `(deficit - 0.5 °C) / positive warming rate`, so both methods use the
same near-target tolerance. No live-run or future rows enter either training set.

Average checkpoint errors within each session, then average session errors;
count independent sessions, not samples. Score only paired model/baseline
checkpoints. Eligible-session coverage includes sessions with an eligible
checkpoint even when either method cannot predict. Enable estimates only with:
at least **6 completed sessions**, **3 evaluated sessions**, paired coverage
>=**60%**, model MAE strictly below baseline and <=**80%** of baseline MAE,
strict wins on >=**60%** of evaluated sessions, and actual remaining time <= raw
p90 on >=**two thirds** of paired checkpoints. Expose counts, paired coverage,
MAE minutes and baseline MAE; do not imply validation on this user's room before
these gates pass. Gates are engineering defaults, not externally calibrated.

## Slow-warming alert

At elapsed **15 minutes** of an observed-start live Auto run, use its first
sample at/after that point, within 60 seconds. Require actual known continuous
observations, at least **80%** of elapsed time actively heating, and still at
least 1 °C below target. Compare actual temperature rise with at least **5**
prior completed runs that have the same checkpoint, heating coverage >=80%,
initial deficit within 1 °C and target within 2 °C (the same optional weather
filter, if at least 5 remain). All historical runs must end before live start.

Raise an in-app warning only if at least **90%** of comparable rises exceed the
current rise and their lower-median rise exceeds it by at least **0.5 °C**.
Replay this rule chronologically on past runs: require **5** evaluable runs and
an alert rate <=**20%** before enabling live alerts. This is a frequency check,
not a measured false-positive rate. It is independent of the ETA gate.
Reference rises intentionally use each past run's full observed 15-minute
outcome, even if its first near-target crossing was earlier; this is an outcome
label, not a future feature for the live run. ETA/baseline training alone stops
at first crossing. All reference runs still end before the live run starts.
Keep one stable warning per live run after the checkpoint, clear when the run
ends; no notification sounds, OS banners, persisted warning or automatic action.
It describes the recorded 15-minute check and may remain after temperature
recovers within the same continuous Auto run; reaching the target hides the ETA,
not that earlier observation. Off/non-Auto/unknown/disconnected/stale state
clears the warning.
Wording: "Warming is slower than comparable past sessions. Cause unknown."
Include actual/typical rise and number of comparisons in details.

## UI, lifecycle and privacy

Both platforms use English. History gains a clearly separate **Heating estimate**
section with status, optional minute range/warning and validation details. Tray
controls show the same compact status/warning. State why no estimate is available:
off, non-Auto, missing/unknown state, stale data, near target, learning progress,
too few analogues, unsuccessful validation or excessive duration. Latest room
sample must be no more than 90 seconds old; known disconnection hides estimates
and alerts immediately in every surface. Expiry is independent of weather work
and the polling interval, including when a window opens or the computer wakes.
Restart requires a fresh observation. Display eligibility uses the most recent
accepted sensor poll even when minute-based persistence skips that sample.
Do not present an old estimate after the live temperature crosses a limit.

Two sampling exceptions preserve those actual outcomes through refits and
restart: immediately save the first near-target crossing of an observed run
starting at least 1 °C below target, and the first accepted 15-minute checkpoint
(within the following 60 seconds) of any observed-start Auto run. Test the
cached context **before** projecting that new observation. Never substitute a
later reading for an already accepted first event. These are real measurements;
the database schema, CSV columns and raw-reading interpretation are unchanged.

Learning refreshes on new stored readings/state transitions, weather/city/device
changes, and stale-state refreshes while windows are hidden. Cache derived
results, including validation, so hover and range selection do not retrain.
Bound history queries and cache each run's first passage/end. Demonstrate
acceptable computation on 30 days including a very long heat-up followed by
many short interruptions, not only a few short clean runs. Attribute weather
separately for ETA and alerts; clear current-match annotations when withholding.
Storage/weather failure must leave manual controls usable and
clear affected prediction data. Existing raw charts and CSV remain unchanged.

No indoor history, model, identifiers or predictions leave this computer. The
existing optional weather requests retain their existing privacy behaviour.
Moving the heater, ventilation, sunlight and other heat sources can invalidate
comparisons; sensor temperature is not whole-room temperature. Real-room
accuracy remains unverified until enough local sessions pass validation.

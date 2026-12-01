# Local heating predictions implementation plan

> **For agentic workers:** Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Preserve other workers' edits.

**Goal:** Local time-to-near-target predictions and conservative in-app slow-warming alerts on all desktop platforms.

**Architecture:** Pure comparable-session calculations mirrored in Swift/Python; bounded per-device SQLite queries and cached derived state; native labels in existing controls/history. No control-command dependency or schema migration.

**Tech Stack:** Swift 6 / SwiftUI / XCTest; Python 3.12 / GTK 3 / unittest; standard libraries only.

**Spec:** `docs/prediction-design.md`.

## Global constraints

English UI; macOS 14+, Linux, FreeBSD 15.1; local-only model; no new dependencies, heater writes, private fixtures, migrations or destructive history operations. All exact algorithm thresholds are defined in the spec.

## Review focus

- Future/live observations must not leak into fitting or validation. ETA/baseline use first-crossing prefixes; alert reference labels intentionally use full observed 15-minute outcomes from already-ended runs.
- Unknown/stale/disconnected/off/device/city transitions clear unsafe visible estimates.
- Validation counts sessions, uses the same near-target tolerance and discloses incomplete coverage.
- Swift/Python rounding, nearest-rank quantiles and boundary behaviour agree on shared synthetic cases.
- Thirty-day data stays bounded/cached and never recomputes during chart hover.

## Tasks

### 1. Pure model and cross-platform contract

Files: create `Sources/HeaterCore/HeatingPrediction.swift`, `unix/duika/prediction.py`, corresponding XCTest/unittest modules and shared synthetic fixtures under `Tests/Fixtures`.

- [ ] Write failing cases for observed starts, completion, 90/91-second gaps, future/invalid data, live-run exclusion, near-target bounds, missing weather, comparable selection and quantiles.
- [ ] Implement the spec's session model, prediction, walk-forward baseline comparison and independently gated alert.
- [ ] Prove a successful nonlinear synthetic profile and a model-no-better profile; verify all withholding and alert boundaries.
- [ ] Preserve actual first-passage and first 15-minute checkpoint readings through sampling/refit/restart; verify 255-second early hit and 900/915-second checkpoint replacements cannot change outcomes.
- [ ] Read the same hand-checkable golden scenarios from both language suites and compare numeric results.

### 2. macOS lifecycle and native surfaces

Files: `Sources/Duika/{HistoryModel,HistoryView,Duika}.swift`; `Tests/DuikaTests/{HistoryModel,HistoryView,HeaterModel}Tests.swift` as needed.

- [ ] Add tests for device/city/range isolation, stale/disconnected/restart behaviour and storage failure.
- [ ] Integrate a separate cached 30-day model; keep raw displayed history and CSV semantics intact.
- [ ] Show English estimate/progress, validation metrics and advisory warning in controls/history; verify native rendering.
- [ ] Run Swift suite and release build.

### 3. Unix lifecycle and native surfaces

Files: `unix/duika/{history,history_window,app,selfcheck}.py`; `unix/tests/test_history.py` and prediction tests.

- [ ] Add the equivalent cache and transitions, including unknown disconnect rows and no-window collection.
- [ ] Add native GTK status/details/warning and installed-wheel smoke assertions for positive and withheld states.
- [ ] Run Python suite, Ruff, wheel build/install and GTK smoke on Linux and FreeBSD through existing CI.

### 4. Documentation, review and delivery

Files: `README.md`, `unix/README.md`, `docs/{design,history-design,timer-insights-design,verification}.md`, version metadata, `build.sh` and `.github/workflows/build.yml`.

- [ ] Update build version to 1.4.0 and explain training, validation, sensor limitations and advisory scope. Strip packaged release debug symbols to omit builder paths and include the MIT license.
- [ ] Run whole-branch code/Python review; fix material findings with regression tests.
- [ ] Run source/asset secret and private-identifier checks; package and verify builds, CI, public source and release.
- [ ] Install the verified Mac bundle while retaining settings/history; confirm read-only collection continues.

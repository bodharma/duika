# Off timer and history insights Implementation Plan

> **For agentic workers:** Use the existing delegated development workflow with
> test-first changes, independent Swift/Python reviews and one final integrated PR.

**Goal:** Add the selected native off timer and history analysis/CSV export.

**Architecture:** Extend validated CX3120 snapshots/commands and the current
control panels. Put pure history calculations/export beside existing history
data, and present them in the current native/GTK History windows.

**Tech Stack:** Swift 6/macOS 14+, SwiftUI/Charts/Foundation; Python 3.12,
GTK 3/Cairo/stdlib; existing CoAP and SQLite implementations.

**Spec:** [Timer and insights design](../../timer-insights-design.md).

## Global constraints

English-first, all three desktop platforms, no new dependencies, no automatic
power-on, no history deletion/schema migration, no sensitive data in public
artifacts. Version 1.3.0; keep one complete PR and preserve user settings.

## Review focus

- A heater turned off since the last poll must receive no off-timer write.
- Unsupported timer state and acknowledgement-only results must not appear confirmed.
- Unknown states, outages and range boundaries must not inflate observed duration.
- Calendar midnight and DST must not duplicate or lose daily durations.
- CSV must snapshot only the selected sources/range, with missing data left empty.

## Task 1: Pure analysis and export

Files: new `Sources/HeaterCore/HistoryAnalysis.swift` and
`Tests/HeaterCoreTests/HistoryAnalysisTests.swift`.

Interfaces: `HistorySummary(room:since:until:calendar:)`, daily rows, and
`HistoryCSV.data(room:outdoor:) -> Data`, consuming existing RoomReading and
OutdoorReading values. Public properties: heatingSeconds, observedSeconds,
warmingRate, minimum, maximum, days; daily rows add date and omit warmingRate.

- [ ] Write failing tests for 60-second known intervals, gaps over90 seconds,
  unknown status, negative/short warming runs, local midnight/DST and CSV rows.
- [ ] Run targeted tests red; implement interval clipping, daily splitting and
  deterministic UTC CSV serialization; rerun green.

## Task 2: Native timer and macOS presentation

Files: HeaterClient.swift; Duika.swift; HistoryModel.swift; HistoryView.swift;
existing/new transport, model, analysis and native rendering tests.

- [ ] Write failing timer parsing/command tests, including fresh off-state
  rejection before control and acknowledgement without confirmed timer/power.
- [ ] Implement the verified field mapping, guarded native command and readback.
- [ ] Add timer controls, hover, summary/daily comparison and native CSV save.
- [ ] Run the native suite and release build; inspect a synthetic chart render.

## Task 3: Unix feature parity

Files: unix/duika/core.py, app.py, history_window.py, new analysis.py;
tests and existing GTK self-check, Unix metadata/guide.

- [ ] Write and run equivalent failing boundary/analysis/export tests.
- [ ] Implement the same calculation rules and guarded timer semantics.
- [ ] Exercise hover, daily rows and an actual synthetic CSV save under GTK/Xvfb.
- [ ] Build/install the wheel and run tests/GTK checks on Linux and FreeBSD.

## Task 4: Review and delivery

Files: release metadata, CI wheel names, guides and verification notes.

- [ ] Update version/docs, run independent Swift/Python reviews and resolve defects.
- [ ] Verify native timer behaviour without turning on heat or altering a
  pre-existing timer; distinguish hardware evidence from simulated tests.
- [ ] Scan public source/history for secrets/private identifiers; publish one
  PR, verify all three platform builds and install the signed Mac update.

Release verification and remaining manual-check limits are recorded in
[verification details](../../verification.md); CI receipts are linked from the
feature PR. This plan records the implementation sequence rather than CI status.

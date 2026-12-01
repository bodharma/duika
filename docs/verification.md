# Verification — 2026-12-01

Current release: **1.4.0**. See the [user and build guide](../README.md),
[Unix installation guide](../unix/README.md) and [current design](design.md).
Results below distinguish automated tests, installed-app observations and
manual checks that have not been performed.

## Version 1.4.0: local heating predictions

The macOS source package build passes **108 Swift tests**, produces the signed
release bundle and passes strict signature verification. The packaged executable
is stripped of debug symbols; builder paths and private device values were
checked, and the app includes its MIT license. Native synthetic renders cover
compact estimates, full history, validation details and independent warnings.

The Unix source passes **133 Python tests** and Ruff. A freshly built wheel was
installed into an Ubuntu 24.04 environment with system GTK/Cairo, then exercised
under Xvfb/DBus from outside the source directory. The smoke check verifies both
tray selections, native controls, CSV, graph ranges, local learning/available
estimates, independent slow-warming alerts, raw observations, city isolation and
collection with windows hidden. It emits actual GDK focus/map/visibility events
and lets GLib expiry/watchdog callbacks fire while weather is pending. Package,
runtime, lock and weather User-Agent versions agree; strict GTK imports select
GTK/GDK 3. The existing build workflow also checks the source on macOS and
FreeBSD 15.1; its current run is the authority for those CI results.

Shared synthetic JSON cases pin cross-platform quantization, remaining-time
ranges and session-level baseline comparisons. Additional tests cover first
passage at 299/300 seconds, early crossing followed by cooling/re-entry, future
and stale rows, live-run exclusion, causal weather, coverage and gated alerts.
Actual critical readings at the first target-band entry and first 15-minute
checkpoint persist between normal minute samples. SQLite regressions preserve
the 255-second early crossing and the original 900-second alert outcome through
915-second refits, weather updates and restart, including prevention of a false
new warning after later cooling.

Cached live projections reuse historical validation without refitting on hover
or graph-range changes. Independent expiry prevents pending weather from
extending a stale estimate. Weather workers perform I/O; current-selection cache
publication stays on the GTK thread. Regression tests cover city/device changes
and stale success/error outcomes. Thirty-day synthetic benchmarks include both
60 completed sessions and a 14-day heat-up followed by frequent short
interruptions; both finish below 0.2 seconds in the local checks.

All tests use synthetic state and disposable databases; they send no heater
commands or indoor history to a model service. Real-room predictive accuracy,
actual sensor calibration, physical sleep/resume, manual macOS interaction and
real desktop tray placement remain unverified. Rendered content and synthetic
GDK events do not establish those behaviours. Estimates stay advisory and are
withheld until each device's recorded history passes the documented gates.

## Version 1.3.0: native off timer and history insights

The signed macOS release build and 79 Swift tests passed. The Unix source wheel
built and installed with 88 passing Python tests. CI checks this same source
on macOS, Linux and FreeBSD; its results are linked from the feature PR.

The native timer accepts guarded 1–12 hour requests and cancellation, with
reported remaining minutes and readback confirmation. Tests cover fresh
off/unsupported/near-expiry rejection, no-op clear, no replay, unknown replies,
timeouts and power-change uncertainty. Uncertain results remain visible through
polling and restart until resolved; Unix flags are scoped to their originating
heater. Pending timer selections survive ordinary refreshes.

On the physical CX3120, an inactive timer was set to one hour and reported
code 2 with 60 minutes remaining. Cancellation then reported code 0 and zero
remaining minutes. Power, mode, target and oscillation matched the initial
state afterward. No power-on, mode, target or oscillation command was sent.

History tests cover both-known-endpoint duration rules, gaps and range clipping,
negative/short warming runs, whole actual temperature endpoints, local-day
splits including 23/25-hour DST days, hover tolerances and raw UTC CSV ordering,
missing values, active targets and exclusion of identifiers. Derived chart and
summary data is cached on reload rather than recomputed on mouse movement.
Native chart content was rendered and inspected with the new insights.

Ubuntu's installed wheel passed actual GTK/Cairo checks for timer guards,
draft preservation, warnings, hover, daily rows, all ranges and a native chooser
writing a real synthetic CSV file. The save snapshot remains fixed when the
display range changes; save errors leave collection available. The existing
platform workflow also checks the installed Unix wheel on FreeBSD 15.1.

The physical one-hour expiry, timer clearing after manual power-off,
cross-controller atomicity and native macOS save-dialog interaction were not
verified. Another controller can change power between a timer pre-read and
write; the UI explains this limit and reports uncertainty rather than sending
speculative cleanup or power commands. Other physical control writes and real
desktop-panel placement remain outside these checks.

## Version 1.2.1: English interface

Application-provided controls, menus, chart labels, accessibility text,
statuses, errors and bundle metadata now use English on every platform.
City search requests English results; persisted locations and history are
unchanged. English is recorded as the primary interface requirement.

All three jobs in the [1.2.1 release checks](https://github.com/bodharma/duika/actions/runs/46718173444)
passed on `main` after [PR #3](https://github.com/bodharma/duika/pull/3) merged.

| Platform | Verified automatically |
| --- | --- |
| macOS | 50 Swift tests, release build and signature verification; native chart content renders for all five ranges. |
| Linux / Ubuntu 24.04 | 54 Python tests, wheel build/install and actual GTK/Cairo widgets under Xvfb, including English control labels and all five ranges. |
| FreeBSD 15.1 VM | 54 Python tests, wheel build/install and the same installed GTK/Cairo smoke check under Xvfb. |

The synthetic native chart render was inspected with English labels. The
signed 1.2.1 app was installed locally; saved history and the selected city
were retained, and fresh read-only observations from the physical heater
continued after restart. No personal location or device identifiers appear
in the retained test artifacts or this documentation.

The public source and Git history passed secret scanning and a check for
private identifiers. Application source and metadata contain English copy;
Cyrillic remains only in intentional Unicode search fixtures. No new tests
contact a physical heater or choose a personal city.

Manual macOS window interaction, real Linux/FreeBSD tray placement, Wayland
host integration, physical control writes and sensor accuracy remain
unverified. Native chart rendering does not exercise AppKit-backed buttons
or the complete window. Xvfb checks do not establish desktop-panel behaviour.

## Version 1.2.0: temperature history

- 50 Swift tests cover private SQLite persistence and UPSERT, device/city
  isolation, inclusive time ranges, missing sensor transitions, sampling,
  background collection without windows, city-change races, provider time and
  weather validation, stepped targets, gaps, downsampling and actual activity.
  Native Swift Charts content renders for all five ranges with synthetic data;
  this render does not exercise AppKit-backed buttons or the window itself.
- 54 Python tests cover the Unix implementation. The installed 1.2.0 wheel
  passes actual GTK/Cairo checks under Ubuntu 24.04 Xvfb, including all five
  ranges, city selection, missing readings and collection with windows hidden.
  A synthetic Cairo graph was visually inspected for target steps, gaps and
  distinct indoor/outdoor scales sharing a time axis.
- Public example requests to Open-Meteo search/current endpoints returned the
  expected schema, Celsius units and a fresh provider timestamp. No personal
  location was selected during these checks. Offline tests cover HTTP failures,
  response validation and late weather replies.
- The signed 1.2.0 macOS bundle was installed locally and saved a fresh
  read-only observation from the physical heater into the owner-only database
  with both app windows closed. No heater control command was sent.

The build workflow also runs the source build, unit tests and installed GTK
smoke on FreeBSD 15.1 with the matching Python SQLite package. CI status is the
authority for that job. Native Mac desktop interaction, physical writes and
every Unix tray host remain outside these automated checks.

## Version 1.1.0: connection and controls

- Fourteen XCTest checks passed: automatic first connection, stale-address
  recovery, saved-identity selection and protection, independent aioairctrl encryption vector,
  corrupted envelopes, CoAP truncation/options, device-state parsing,
  command bounds, host validation, actual UDP read/control, saved identity
  rejection before write, and rejection of acknowledgement without readback.
- The packaged native client also read a synthetic heater served by independent
  aiocoap + aioairctrl 0.3.1 implementations. Decoded 21.3 °C room temperature,
  22 °C target, power off. Only sync/status/observation-cancel requests occurred.
- Release build, plist lint and strict local signature verification passed.
- Independent code review completed. Corrected saved identity preservation
  across IP changes and offline state after a failed discovery.

Real heater: privileged Nmap ARP discovery located the exact supplied MAC.
The installed native app's read-only CLI successfully read a physical
CX3120/01 on firmware 0.3.9, including temperature, power, mode, target and
oscillation. Local app preferences were configured with the verified address
and device identity; addresses and identifiers are not retained in this repo.
No real heater control commands were sent, so physical writes remain unverified.

Unix: 31 Python unit tests passed on Ubuntu 24.04 arm64 with Python 3.12.
The source wheel built successfully, included the MIT license, and installed.
The installed GTK app passed its Xvfb smoke check with a real AppIndicator
selection and X11 fallback, all controls, disconnected state, and unknown target
temperature after reopening the controls. These tests used synthetic data and
sent no heater traffic.

FreeBSD 15.1 has a dedicated source-build, unit-test and GTK smoke job in CI.
Its actual result is reported by the repository's build checks.

Native macOS visual inspection was unavailable in this session. Real desktop
tray placement, Wayland host integration and physical writes were not verified
on Unix; the automated GTK checks do not establish those outcomes.

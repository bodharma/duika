# Verification — 2026-12-01

Current release: **1.2.1**. See the [user and build guide](../README.md),
[Unix installation guide](../unix/README.md) and [current design](design.md).
Results below distinguish automated tests, installed-app observations and
manual checks that have not been performed.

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

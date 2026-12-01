# Verification — 2026-12-01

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

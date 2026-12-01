# Verification — 2026-12-01

- Nine XCTest checks passed: independent aioairctrl encryption vector,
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

UI: compiled but not launched or visually inspected; explicit desktop-control
permission has not been provided. The bundle can be opened by the user.

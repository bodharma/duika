# Duika

A native macOS menu bar app for a Philips CX3120 already paired to home Wi-Fi.
The user wants the same quick access as a menu bar recording app.

English is the primary and default interface language across macOS, Linux and
FreeBSD. Apply it to controls, chart labels, accessibility text, errors, app
metadata and city-search results. Preserve user-entered names, saved locations
and Unicode input; changing interface copy must never reset user data.

Use SwiftUI MenuBarExtra with a compact window: room temperature, power,
target temperature (1–37 °C, Auto mode), Auto / Low / Medium / High / Fan,
and 45° oscillation. Show connection failures and last refresh explicitly.
Opening the panel starts discovery when no address is saved. A failed saved
connection automatically triggers discovery and matches the saved device ID,
including when several heaters respond. Manual IP entry is an advanced fallback.
Store only the chosen local IP and device identifier in UserDefaults.
Connect using the existing Philips encrypted CoAP protocol; use Apple's
CommonCrypto and BSD sockets without external runtime dependencies.

A Python helper would reuse aioairctrl directly but would require a Python
runtime. Home Assistant/Homebridge would require an extra running service.
Native Swift is the implementation choice for this single-device Mac app.

Scope: protocol and device mapping, UI state and menu, package metadata,
local discovery/manual IP, tests, build/install instructions and attribution.
No schedules, cloud credentials, multi-device management or automatic heating.
Launching or reconnecting never changes power, mode or temperature.
Verify model and device ID before writing; reject invalid ranges and unknown
devices. Show a control as confirmed only after reading its value back.

## Implementation and checks

1. Test encryption against an independent aioairctrl vector; test malformed
   CoAP packets, device identification, temperature conversion and commands.
2. Implement bounded UDP exchanges and read-only discovery; cancel one-shot
   observations. Keep network work off the main actor and serialize controls.
3. Build the SwiftUI menu and signed local app bundle with network usage text.
4. Run tests and a local simulated heater through the actual CLI transport;
   read the real heater if reachable. Never turn on heat during verification.
5. Review the complete change, build release and install into ~/Applications.
   Report hardware and visual checks separately from tests.

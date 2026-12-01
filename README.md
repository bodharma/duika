# Дуйка / Duika

A small native macOS menu bar controller for Philips CX3120 heaters already
connected to Wi-Fi with Philips Air+. macOS 14 or newer; no Python, Home
Assistant, cloud account or background service required.

## Use

1. Open `Duika.app` and click the heater icon in the Mac menu bar.
2. Allow Local Network access when macOS asks.
3. Click **Знайти**, or enter the heater's IPv4 address from Air+ or your router
   and click **Підключити**. The Mac must be able to reach UDP port 5683.
4. Use power, Auto / Low (900 W) / Medium (1200 W) / High (2000 W) / Fan,
   target temperature in Auto (1–37 °C), and 45° oscillation.

Power changes only when explicitly requested. Startup, discovery and reconnect
only read status. Changing mode does not send an implicit power-on command.
Controls display confirmed device readings rather than optimistic changes.
An error disables controls until a successful refresh. Closing or quitting
the app leaves the heater's own settings in effect.

The app refreshes every 15 seconds while the panel's task is active, and
immediately after each command. Discovery searches physical IPv4 interfaces
with networks up to /24; use manual IP for larger or routed networks.
Only the selected IP and device identifier are saved in local preferences.
A different device identifier at any address is rejected before any control
command is sent, including after an IP change or discovery. Re-pairing/replacing the heater requires clearing the saved
binding with `defaults delete local.duika.mac heaterDeviceID` while the app is
closed, then reconnecting to the confirmed address.

Local CoAP is reverse engineered, and firmware compatibility needs a real
device check. Its fixed-secret encryption is the device's existing protocol;
use it on a trusted LAN. No internet listener or telemetry is included.

## Build and install

Requires Swift 6 / Xcode Command Line Tools. From this repository:

```sh
bash build.sh
mkdir -p ~/Applications
ditto dist/Duika.app ~/Applications/Duika.app
```

The bundle is signed locally (ad hoc), rather than distributed or notarized.
No automatic login item is installed. Add it in System Settings → General →
Login Items if desired.

Read-only terminal diagnostics:

```sh
dist/Duika.app/Contents/MacOS/Duika --discover
dist/Duika.app/Contents/MacOS/Duika --status 192.168.1.20
```

Tests include an independent aioairctrl encryption vector, malformed input,
identity binding, and command acknowledgement/readback through a simulated
heater on loopback UDP. See [protocol attribution](THIRD_PARTY_NOTICES.md).

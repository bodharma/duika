# Duika application design · 1.4.0

**Last updated:** 2026-12-01

Duika provides local desktop controls for one selected Philips CX3120 already
paired to Wi-Fi through Philips Air+. macOS uses a native SwiftUI menu bar panel;
Linux and FreeBSD use a GTK 3 controls window and tray menu. Temperature history
opens in a separate window on all three platforms.

## Interface and runtime

English is the primary and default interface language, including controls,
history charts, accessibility text, errors and app metadata. There is no language
picker. City search requests English results (`language=en`); Unicode queries,
provider names and existing saved city names remain intact.

The controls show room temperature, explicit power on/off, Auto / Low · 900 W /
Medium · 1200 W / High · 2000 W / Fan, Auto target temperature (1–37 °C), and 45°
oscillation. Connection state, errors and unconfirmed changes remain visible.
Changing a mode or target never adds a power-on command.
The off timer supports a guarded native 1–12 hour countdown and cancellation.
History adds exact hover observations, daily comparison, observed heating and
warming summaries, and explicit CSV export. See the
[timer and insights design](timer-insights-design.md) for the guard/calculation rules.

Heater polling and history collection start when the app launches, without
opening History or the macOS panel. Polling repeats about every 15 seconds and
recovers a failed saved connection through discovery of the same device ID.
Collection continues with windows hidden while the process runs. On Unix, closing
the controls window without a working tray host quits the app. No login autostart
or background service is installed; quitting leaves the heater's settings intact.

## Architecture

```text
macOS: SwiftUI panel + History window
       HeaterModel -> HeaterCore -> encrypted UDP CoAP -> heater
                   -> HistoryModel -> SQLite + Apple Charts
                                   -> URLSession -> Open-Meteo

Unix:  GTK controls/tray + History window
       asyncio worker -> Controller -> aioairctrl -> encrypted UDP CoAP -> heater
                      -> History -> sqlite3 + Cairo
                                 -> standard HTTPS client -> Open-Meteo
```

| Area | macOS | Linux / FreeBSD |
| --- | --- | --- |
| Runtime | macOS 14+, Swift 6, SwiftUI | Python 3.12+, system GTK 3 / PyGObject; FreeBSD 15.1 uses matching Python 3.12 packages |
| Heater transport | `Sources/HeaterCore`, CommonCrypto and BSD sockets | `unix/duika/core.py`, aioairctrl 0.3.1 |
| Discovery and selection | `Sources/Duika/Duika.swift`, `HeaterDiscovery` | `unix/duika/controller.py`, `unix/duika/discovery.py` |
| History and weather | `Sources/Duika/HistoryModel.swift`, HeaterCore history/weather clients | `unix/duika/history.py`, `unix/duika/weather.py` |
| Local prediction | `Sources/HeaterCore/HeatingPrediction.swift`, cached by `HistoryModel` | `unix/duika/prediction.py`, cached by `History` |
| Presentation | SwiftUI, Apple Charts | GTK 3, Cairo, AppIndicator or X11 StatusIcon |

Network work runs outside UI updates. Commands are serialized, verify the
CX3120 model and stable device identity before writing, and read back the result
before confirming it. Startup, discovery and reconnection perform no writes.
If multiple new heaters respond, the user selects one explicitly. A different
device at a saved address never replaces the saved identity in the background.

macOS discovery scans active `en*` IPv4 interfaces on /24–/30 subnets; manual IPv4
entry is an advanced fallback. Unix discovery covers /24–/30, or the interface's
own /24 portion on a larger subnet. Both use local UDP port 5683 and do not
discover across routed/VLAN or isolated networks. See the installation guides
for connectivity and tray requirements.

## Local data and privacy

| Data | macOS | Linux / FreeBSD |
| --- | --- | --- |
| Selected device ID and verified address | `local.duika.mac` preferences | `$XDG_CONFIG_HOME/duika/device.json`, default `~/.config/duika/device.json` |
| Selected city and coordinates | Same preferences | History database |
| Unconfirmed timer warning | Same preferences | Private device-scoped flags in `timer-warning.json` beside `device.json` |
| Temperature/status history | `~/Library/Application Support/Duika/temperatures.sqlite` | `$XDG_DATA_HOME/duika/history.sqlite3`, default `~/.local/share/duika/history.sqlite3` |

SQLite files have owner-only permissions. Histories stay separate by device or
city and are never automatically deleted. Settings and history live outside the
app bundle, source checkout and virtualenv. Quit before replacing the bundle or
reinstalling the wheel; normal updates preserve those files.

Heater control requires no cloud login, router credentials or API key. Optional
city searches send the query to Open-Meteo geocoding; weather requests send the
selected city's coordinates. Heater identity, LAN addresses and indoor readings
are not sent to the weather provider. The fixed-secret heater protocol is
intended for a trusted LAN. Weather or storage failures leave controls available.

## Scope and verification

This version includes local controls, a native off timer, bounded discovery,
device identity checks, private temperature history, analysis/CSV export and
optional outdoor model weather, local time-to-near-target estimates and
in-app slow-warming warnings. Predictions must pass per-device chronological
validation against the observed warming-rate baseline. They never issue heater
commands and are independent of the selected chart range; see the
[prediction design](prediction-design.md). Recurring schedules, OS notifications,
energy estimates, multi-device management and a 24/7
collector are outside this version.

Build/test coverage includes protocol vectors, malformed packets, command
mapping, discovery, persistence, history gaps, English interface copy and
synthetic GTK interactions. Passing these checks does not establish physical
heater writes, live weather availability or integration with every desktop tray.

Use the [main guide](../README.md) or [Unix installation guide](../unix/README.md)
to build and run Duika. The [history design](history-design.md) specifies sampling
and chart behaviour; [verification details](verification.md) records checks and
their limits. See [protocol attribution](../THIRD_PARTY_NOTICES.md).

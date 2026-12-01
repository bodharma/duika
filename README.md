# Duika · 1.2.1

Desktop tray controls for Philips CX3120 heaters on macOS, Linux and FreeBSD.
Pair the heater with your home Wi-Fi using Philips Air+, then Duika finds it
locally. No cloud login, router password or manual IP is needed for normal use.
English is the default interface language on every supported platform, including
controls, history charts, city search, status messages and errors.

| Platform | App | Build from source |
| --- | --- | --- |
| macOS 14+ | Native SwiftUI menu bar panel | Swift 6 / Xcode Command Line Tools |
| Linux | GTK 3 controls and system tray | Python 3.12+ and system GTK bindings |
| FreeBSD 15.1 | GTK 3 controls and X11 tray | Python 3.12 and matching GTK bindings |

## Controls

- Room temperature and heater activity.
- Explicit power on/off, Auto, 900 W, 1200 W, 2000 W and fan modes.
- Auto target temperature from 1 to 37 °C, plus 45° oscillation.
- Automatic discovery and recovery when the saved address stops responding.

Duika remembers the selected device's identity and checks it before every
control command. A different heater at the old address is never adopted
in the background. Startup, reconnect and discovery do not change power or mode.
Changes are shown as confirmed only after reading them back from the heater.

## Temperature history

Open **History** from the tray controls for a separate window. It starts at
3 hours; switch to 12 hours, 24 hours, 3 days or a week. The main plot compares
temperature near the heater with the active Auto target. A separate smaller
outdoor plot shares its time range and has its own Celsius scale. The activity
strip distinguishes actual heating, thermostat idle, fan and power off.
The heater's sensor measures its surroundings, not the whole apartment.

Choose a city inside that window, including its region/country. Optional
outdoor weather is an [Open-Meteo model estimate](https://open-meteo.com/en/docs),
updated every 15 minutes and labelled with the provider's observation time.
City names are sent to Open-Meteo's geocoding API; only the selected city's
coordinates are sent for weather. No location is selected automatically.
Open-Meteo and [GeoNames](https://www.geonames.org/) attribution appears in the app.

Fresh heater readings are stored about once a minute, plus changes to target,
mode, power or heating state. Collection continues with both windows closed
while Duika is running. History begins when collection starts: sleeping,
quitting and connection loss leave gaps. City and device histories stay
separate. Weather or storage errors do not disable heater controls.

## macOS source build

```sh
git clone https://github.com/bodharma/duika.git
cd duika
bash build.sh
mkdir -p ~/Applications
ditto dist/Duika.app ~/Applications/Duika.app
open ~/Applications/Duika.app
```

Click the heater icon in the Mac menu bar. Allow Local Network access if macOS
asks. The app searches automatically at startup; **Find heater** repeats the
search. **Manual address** is an advanced fallback. With several new heaters,
select the intended device explicitly; a saved identity is never replaced by
another device just because its address changes.

The locally built bundle is signed ad hoc; it is not a notarized distribution.
No login item or background service is installed. Quitting leaves the heater's
own settings in effect.

## Linux and FreeBSD source builds

Follow the [platform installation and desktop instructions](unix/README.md).
They build an installable wheel from this source and include GTK dependencies,
desktop launcher registration and offline verification commands.

Linux uses AyatanaAppIndicator/AppIndicator where available. GNOME needs an
AppIndicator host extension. FreeBSD/X11 can use GTK's legacy StatusIcon with
a notification-area panel. A plain Wayland desktop cannot use that X11 fallback;
see the platform guide for the exact tray requirements.

## Network and local data

The heater must be reachable over local UDP port 5683. Discovery is limited to
directly attached IPv4 networks and at most a /24 per interface; routed, isolated
or IPv6-only networks need separate connectivity. Exact discovery bounds are
documented in each platform's guide.

The selected device ID and verified address are saved in macOS preferences
for `local.duika.mac`, or a private Unix configuration file. macOS stores the
selected city in those preferences and temperature history in
`~/Library/Application Support/Duika/temperatures.sqlite`. Unix stores history
and the selected city under `$XDG_DATA_HOME/duika/history.sqlite3`, falling back
to `~/.local/share/duika/history.sqlite3`. Databases have owner-only permissions;
history is never automatically deleted. These files are outside the source
checkout and are not uploaded. Weather requests contain no heater identity,
LAN address or indoor measurements. No account or API key is required.
The device's fixed-secret CoAP protocol is
reverse engineered and is intended for use on a trusted LAN.

## Checks

```sh
swift test
cd unix
python -m unittest discover -s tests -v
```

The [build workflow](.github/workflows/build.yml) builds macOS and Linux and
runs the Unix build/tests in a FreeBSD VM. Unix GTK smoke tests use synthetic
data under Xvfb and never contact a heater. These checks do not establish
physical write behaviour or integration with every desktop panel.

See [verification details](docs/verification.md) and [protocol attribution](THIRD_PARTY_NOTICES.md).
Source is available under the [MIT License](LICENSE).

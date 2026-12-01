# Duika · 1.4.0

**Last updated:** 2026-12-01

Desktop tray controls for Philips CX3120 heaters on macOS, Linux and FreeBSD.
Pair the heater with your home Wi-Fi using Philips Air+, then Duika finds it
locally. No cloud login, router password or manual IP is needed for normal use.
English is the primary and default interface language on every supported
platform, including controls, history charts, accessibility text, status messages
and errors. There is no language picker.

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

## Device-side off timer

While the heater is on, choose **1–12 hours** under **Off timer** and click
**Set** on macOS or **Apply** on Unix. **Cancel** clears it on macOS;
choose **Off** and apply on Unix. Remaining minutes come from the device,
refreshed with heater observations. The device owns the countdown, so it does
not depend on the desktop app staying open.

Changes require a fresh verified on-state and supported timer fields. Controls
are unavailable while off or during the final minute of an active countdown.
A timer set while off can schedule power-on instead; avoid changing power from
another controller during a timer request. Uncertain results stay visible
through refreshes and restart until a clear timer is observed or an explicit
timer action is confirmed. Duika never retries a timer write or adds a power
command. This is an off timer, not a recurring schedule.

## Temperature history

Open **History** from the tray controls for a separate window. It starts at
**3 hours**; switch to **12 hours**, **24 hours**, **3 days** or **7 days**. The main
plot compares temperature near the heater with the active Auto target. A separate smaller
outdoor plot shares its time range and has its own Celsius scale. The activity
strip distinguishes actual heating, thermostat idle, fan and power off.
The heater's sensor measures its surroundings, not the whole apartment.

Choose an optional weather location inside History:

| Platform | City selection |
| --- | --- |
| macOS | Click **Choose city** (or the current city), type in **City name**, then choose a result. Search runs automatically. |
| Linux / FreeBSD | Type in **City name**, click **Search city**, then choose a result from the dropdown. |

Check the result's region and country before selecting. Searches request English
results, while Unicode input and existing saved/provider names are preserved.
Outdoor weather is an [Open-Meteo model estimate](https://open-meteo.com/en/docs),
updated every 15 minutes and labelled with the provider's observation time.
City names are sent to Open-Meteo's geocoding API; only the selected city's
coordinates are sent for weather. No location is selected automatically.
Open-Meteo and [GeoNames](https://www.geonames.org/) attribution appears in the app.

Fresh heater readings are stored about once a minute, plus changes to target,
mode, power, heating state or sensor availability. The first near-target
crossing and first 15-minute prediction checkpoint are also saved immediately
as real sensor readings, so later refreshes cannot lose those events.
Collection starts at launch
without opening either window and continues with both windows closed
while Duika is running. History begins when collection starts: sleeping,
quitting and connection loss leave gaps. City and device histories stay
separate. Weather or storage errors do not disable heater controls.

Hover over either temperature plot for actual nearby observations and their
timestamps. The insights summary shows room minimum/maximum, observed heating
time, known-state coverage and net warming rate. The daily comparison groups the
selected range by local date. A partial day or missing interval is not treated
as a complete day of data. Warming rate uses continuous heating runs of at least
five minutes with valid temperatures; a negative rate means cooling.

**Export CSV** snapshots the displayed range and selected device/city, then
opens a save dialog. Heater and outdoor observations retain separate UTC
timestamps; missing values remain empty. The export contains readings and
state, not device identifiers, addresses, city names or coordinates. Keep
personal exports outside the public source checkout. See the
[timer and insights design](docs/timer-insights-design.md) for calculation and
CSV column details.

## Local heating estimates and alerts

The controls and History window include **Heating estimate**. Duika learns
from completed Auto heat-up sessions for the selected heater over the last
30 days, independently of the displayed chart range. It compares actual time
remaining in similar past sessions and optionally filters by comparable outdoor
temperature for the chosen city. Weather is omitted when suitable observations
are unavailable; the UI says whether it was used.

An estimate describes reaching **within 0.5 °C of the Auto target near the
heater**. It shows a range in five-minute steps, not an exact countdown. Learning
requires observed heater starts or target changes, an initial deficit of at
least 1 °C and an uninterrupted observed completion. No estimate appears until
there are at least six completed sessions and three independently evaluated
sessions, with better errors than the existing warming-rate baseline. The
validation details show the actual evidence and coverage. “Learning” or
“not validated” is expected with short or unsuitable history.

A separate, history-checked warning can flag unusually slow warming after
15 minutes of mostly active heating. It compares observed temperature rise,
states **cause unknown**, and never diagnoses an open window or heater fault.
It needs sufficient comparable sessions and its own historical replay check;
it can remain unavailable even when an ETA is ready. Warnings appear inside
Duika, without system notifications.

Both features are advisory and run locally with no new account, model download,
API key, GPU or heater commands. They stop showing estimates/alerts for
disconnected, stale, off, non-Auto or unknown state. They do not schedule heating
or change a target. Moving the heater, ventilation and other heat sources can
make past sessions unrepresentative. Only successful observed heat-ups train
the ETA, so this is not a guarantee that the target will be reached.

The [prediction design](docs/prediction-design.md) specifies matching, accuracy
gates and alert thresholds. Charts, observed summaries and CSV retain their
existing measurement-only meanings; predictions are not inserted into history
or exported as measurements.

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

To update, choose **Quit** in Duika, then run these commands from the existing
checkout. Settings and history remain in the local data locations below;
replacing the bundle does not delete them.

```sh
git pull --ff-only
bash build.sh
ditto dist/Duika.app ~/Applications/Duika.app
open ~/Applications/Duika.app
```

## Linux and FreeBSD source builds

Follow the [platform installation and desktop instructions](unix/README.md).
They build an installable wheel from this source and include GTK dependencies,
desktop launcher registration and offline verification commands.

Linux uses AyatanaAppIndicator/AppIndicator where available. GNOME needs an
AppIndicator host extension. FreeBSD/X11 can use GTK's legacy StatusIcon with
a notification-area panel. A plain Wayland desktop cannot use that X11 fallback;
see the platform guide for the exact tray requirements.

## Network and local data

The heater must be reachable over local UDP port 5683. macOS discovery scans
active Ethernet/Wi-Fi (`en*`) IPv4 interfaces with /24–/30 subnets and skips larger
subnets; **Manual address** can reach a known IPv4 address where routing permits.
Unix discovery covers /24–/30 subnets, or the interface's own /24 portion on a
larger subnet. Discovery does not cross routed/VLAN or isolated networks and
does not support IPv6-only networks.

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

See the [application design](docs/design.md), [history design](docs/history-design.md),
[verification details](docs/verification.md) and [protocol attribution](THIRD_PARTY_NOTICES.md).
Source is available under the [MIT License](LICENSE).

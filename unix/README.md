# Duika for Linux and FreeBSD · 1.4.0

**Last updated:** 2026-12-01

Native GTK 3 tray controls for the Philips CX3120: room temperature, explicit power on/off, Auto / 900 W / 1200 W / 2000 W / fan, Auto target temperature (1–37 °C), and 45° oscillation. The tray menu opens a compact controls window and a separate temperature History window. English is the primary and default language for controls, chart labels, accessibility text, status messages and errors. There is no language picker.

Duika finds heaters automatically on startup and retries every 15 seconds after loss of connection. It remembers the selected device's stable identity, checks that identity and the CX3120 model before every command, and confirms each command by reading the device back. Changing mode or temperature never adds a power-on command. If several heaters are found, select the intended device in the window; a missing saved device is never replaced automatically with another heater.

## Ubuntu / Debian source install

Use Ubuntu 24.04+ or Debian 13+ with their system Python (3.12 or newer). GTK bindings must match that Python; an unrelated downloaded Python cannot reuse the system GI extension.

```sh
sudo apt update
sudo apt install git python3-venv python3-pip python3-dev build-essential iproute2 \
  python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 librsvg2-common

git clone https://github.com/bodharma/duika.git
cd duika/unix
python3 -m venv --system-site-packages .venv
. .venv/bin/activate
python -m pip install --upgrade pip build
python -m build --wheel
python -m pip install dist/duika-1.4.0-py3-none-any.whl
duika
```

Run inside your logged-in desktop session, as your normal user. The dependency on [aioairctrl 0.3.1](https://pypi.org/project/aioairctrl/0.3.1/) supplies encrypted CoAP; GTK and its native bindings come from the OS, following [PyGObject's system-package approach](https://pygobject.gnome.org/getting_started.html).

## FreeBSD source install

Use FreeBSD 15.1 with an existing X11 desktop and notification-area panel (for example Xfce). Run `pkg` as root, then build/run as your desktop user. This path deliberately uses matching Python 3.12 packages:

```sh
pkg install git python312 py312-pip py312-pygobject py312-sqlite3 gtk3
```

The current [official PyGObject port](https://github.com/freebsd/freebsd-ports/blob/main/devel/py-pygobject/Makefile) is `devel/py-pygobject`, not the former `py-gobject3`. Check `pkg search -x 'py312-pygobject.*'` if a configured quarterly repository lacks this flavour. With a checked-out ports tree, build the missing matching bindings using `make -C /usr/ports/devel/py-pygobject FLAVOR=py312 install clean`; do not mix bindings for a different Python. Python's native cryptography dependency may compile from source on FreeBSD; the base system C compiler and headers are required.

As the normal desktop user:

```sh
git clone https://github.com/bodharma/duika.git
cd duika/unix
python3.12 -m venv --system-site-packages .venv
. .venv/bin/activate
python -m pip install --upgrade pip build
python -m build --wheel
python -m pip install dist/duika-1.4.0-py3-none-any.whl
duika
```

The same Python source serves Linux and FreeBSD; FreeBSD interface discovery reads `/sbin/ifconfig -a`. No Linux networking commands are used on FreeBSD.

## Updating an existing installation

Choose **Quit** from Duika's tray menu or controls window. From the existing checkout, run `git pull --ff-only`, then repeat your platform's wheel build/install commands above in the same virtualenv and launch `duika` again. The install commands target version 1.4.0. Reinstalling the wheel preserves the settings and history stored outside the source checkout and virtualenv; keep the local data files listed below.

## Desktop launcher and tray requirements

The wheel includes a `.desktop` entry and SVG icon. Virtualenv installation keeps its launcher data inside the environment; register a launcher with its exact executable path once, after activating the environment:

```sh
mkdir -p "$HOME/.local/share/applications" "$HOME/.local/share/icons/hicolor/scalable/apps"
python -c 'from pathlib import Path; import sys; p=Path.home()/".local/share/applications/duika.desktop"; p.write_text(Path("share/duika.desktop").read_text().replace("Exec=duika", "Exec=\"" + sys.prefix + "/bin/duika\""))'
cp duika/duika.svg "$HOME/.local/share/icons/hicolor/scalable/apps/duika.svg"
```

Keep the source and its virtualenv in a durable directory. Start Duika from the application menu, or run `duika` in the activated environment. It does not enable automatic login startup or install a service.

AyatanaAppIndicator3 is preferred, then AppIndicator3. A status-notifier host is required: KDE Plasma has one; GNOME needs its AppIndicator/KStatusNotifierItem extension enabled. On Wayland, use that indicator path and a compatible host. If neither indicator binding is installed, Duika uses GTK's X11 `StatusIcon`, which requires an X11 tray panel and is [deprecated in GTK 3](https://docs.gtk.org/gtk3/class.StatusIcon.html). The controls window remains available on startup when no tray is present. Plain Wayland does not support the legacy X11 tray fallback. Tray text visibility depends on the panel; the window always shows room temperature and state.

## Offline verification

All checks below use synthetic state; none contacts or controls a heater. From `unix/`, in the activated environment:

```sh
python -m unittest discover -s tests -v
python -m build --wheel
```

On Ubuntu / Debian, install the headless display dependencies and exercise the installed app:

```sh
sudo apt install xvfb xauth dbus-x11
xvfb-run -a dbus-run-session -- duika --self-check
```

On FreeBSD, install `xorg-vfbserver` and `dbus`, then run the same GTK check with an explicit display (base `/bin/sh` syntax):

```sh
(
  set -e
  Xvfb :99 -screen 0 1024x768x24 &
  DUIKA_XVFB_PID=$!
  trap 'kill "$DUIKA_XVFB_PID" 2>/dev/null || true' EXIT
  for attempt in 1 2 3 4 5; do
    test -S /tmp/.X11-unix/X99 && break
    sleep 1
  done
  DISPLAY=:99 dbus-run-session -- duika --self-check
)
```

The smoke check constructs both the normal indicator selection and forced X11 fallback, renders actual GTK/Cairo widgets, clicks every heater control, checks all five history ranges and missing data, selects synthetic cities, and verifies collection with both windows hidden. Disconnected/unknown-target controls stay disabled. Xvfb does not verify icon placement in a real desktop panel, a Wayland compositor, LAN reachability, or physical heater behaviour.

## Network and local data

Duika sends local UDP CoAP requests on port 5683. Startup discovery sends sync requests twice to directly attached IPv4 broadcast-capable networks: the full subnet for /24–/30, or only the interface's own /24 portion on a larger network. IPv6-only, routed/VLAN discovery and a heater outside that /24 portion are unsupported. Heater discovery/control needs no root privileges, Nmap, cloud service or account. Optional city search and outdoor weather use Open-Meteo HTTPS. Client isolation and firewalls can block discovery. The Wi-Fi indicator and physical heater safety controls remain the device's responsibility.

The selected device ID and last verified IPv4 address are saved with file mode 0600 in `$XDG_CONFIG_HOME/duika/device.json` (default `~/.config/duika/device.json`). That file contains only the device identity and address. Temperature/status history and the selected city are saved separately in private SQLite storage described below. No cloud credentials or account are stored. An unreadable/corrupt saved selection stops startup rather than selecting a different heater; remove that local file to choose again. Removing it does not change heater settings.

No real heater write test is part of the build or self-check. Successful synthetic tests establish command mapping and safety checks; hardware, the target LAN and actual Linux/FreeBSD desktop integration must be verified separately.


## Temperature history and optional outdoor weather

Open **History…** from the tray or **History** in the controls window. The separate window defaults to **3 hours**; the exact choices are **3 hours**, **12 hours**, **24 hours**, **3 days** and **7 days**. The blue room line measures near the heater; the orange stepped line appears only for an active Auto target (power on, Auto mode, known target). The smaller green outdoor plot has its own labelled Celsius scale and shares the time axis. The coloured strip shows reported heating, idle, fan, off or unknown activity; power-on alone never means heating.

The running app starts collection at launch and records fresh room/status snapshots about once a minute and immediately when power, mode, target, reported heating state or sensor availability changes. The actual first near-target crossing and first 15-minute prediction checkpoint are saved immediately even between minute samples; these remain real sensor rows with the same schema and CSV columns. Collection continues with both windows hidden while the process runs. Closing the controls window hides it when a tray host is available; without a tray host, closing it quits the app. It records no past room data at first launch and never carries an old reading forward as a new measurement. Missing readings and disconnected periods break the line; sleep/long gaps also break room lines after 90 seconds and outdoor lines after 22.5 minutes. Lines stop at their last observation. No background service or login autostart is installed.

City search is inside the History window. Type at least two characters in **City name**, click **Search city** (or press Enter), then select the correct city, region and country from the result dropdown. Search requests English names (`language=en`), while Unicode input and the provider's returned spelling are preserved. Existing saved city names are not translated or reset. There is no default location, GPS lookup or account/API key. Search terms go only to `https://geocoding-api.open-meteo.com/v1/search`; the selected coordinates go only to `https://api.open-meteo.com/v1/forecast` for Celsius `temperature_2m` current data every 15 minutes. Normal TLS certificate checks apply, redirects are rejected, and responses have time/size/value validation. A city change keeps histories separate and discards late responses from an old selection. Weather/storage failures do not disable heater controls.

Outdoor temperature is an [Open-Meteo model estimate](https://open-meteo.com/en/docs), not a sensor at the user's house. The window links the provider, [CC BY 4.0 attribution](https://open-meteo.com/en/terms), and [GeoNames](https://www.geonames.org/) for geocoding; it shows the last provider observation time. Stored timestamps are UTC seconds; labels use the desktop's local time zone. Weather timestamps come from the provider, rather than the fetch time.

The database is `$XDG_DATA_HOME/duika/history.sqlite3` (default `~/.local/share/duika/history.sqlite3`), created with mode 0600 inside a private directory. Room rows are keyed by stable device ID and timestamp; outdoor rows by city ID and observation timestamp. Exact duplicate keys update the same observation. The selected city's name, region, country and coordinates stay in that local database. Indexed range queries are inclusive and sorted. Data is never automatically deleted; quitting stops collection, and old observations remain available on the next launch.

For a synthetic chart image during the offline GTK smoke check, set `DUIKA_SELF_CHECK_IMAGE=/tmp/duika-history.png` before `duika --self-check`. This optional test artifact contains only synthetic data; it is not a screenshot of the user's heater or location. Real desktop tray placement, physical temperature accuracy and live provider/LAN availability remain separate runtime checks. Schedules, energy estimates and a 24/7 collector are outside this version.

See the [main guide](../README.md), [application design](../docs/design.md), [history design](../docs/history-design.md) and [verification details](../docs/verification.md).


## Native off timer

The controls window offers **Off timer → Off / 1–12 hours → Apply**. Nothing is sent when opening the window, changing the selection or refreshing. The device-reported remaining minutes and the last observation time are shown; Duika does not invent a local countdown. An existing code-1 timer is recognized and displayed using the reported minutes rather than an assumed duration.

Changes require a fresh matching CX3120 identity, power on and both timer fields. A timer set while the heater is off can arm delayed power-on, so the controls remain read-only while off or unsupported. A running timer with one minute or less remaining also stays read-only. Canceling an already-clear 0/0 timer only reads the device. Another controller can still change power between a read and a write; an unexpected power change is reported as uncertain, with no speculative cleanup or automatic retry. Timeouts, interrupted confirmation and unknown acknowledgements after a timer write also remain uncertain; aioairctrl's false result does not prove that the heater rejected the write.

The command sends only `D03110`: 0 cancels; codes 2–13 request 1–12 hours. A setting succeeds only after the device reports the requested code, a remaining value within one minute of the requested duration and power still on. Cancel requires 0/0 and preserved power. Physical verification covers a one-hour timer and cancellation with the other controls unchanged; the other durations are covered by synthetic protocol tests and have not each been physically tested. No build or self-check controls a real heater.

Timer uncertainty warnings are scoped to each heater's stable device ID and survive successful polls, identity switching, reconnection and restart. A warning clears only for its originating heater after a verified timer 0 / remaining 0 reading or a successful explicit timer action on that heater. Switching to a different heater with a clear timer does not clear the first heater's warning; multiple pending origins are retained independently. A separate private `$XDG_CONFIG_HOME/duika/timer-warning.json` preference (default `~/.config/duika/timer-warning.json`) stores a private map of device IDs to boolean warning flags and uses mode 0600; IDs are not logged or exported, and the history schema is unchanged. The earlier single-boolean preference is associated with the saved heater identity before switching devices. If saving that preference fails, the warning remains in memory and the app explains that it may not survive restart, while controls continue. A later observation retries the preference save.

## History insights and CSV

Move over either chart to see the closest actual room observation within 45 seconds and outdoor observation within 675 seconds. Their actual local timestamps are shown separately; missing readings stay blank. No interpolated temperature is presented as an observation.

The selected-range summary shows measured room minimum/maximum, observed heating time, known-state coverage and net warming rate. The daily table uses local calendar dates, splits intervals at midnight including daylight-saving changes, and includes partial days. Daily coverage refers to the part of the day inside the selected range. Only adjacent samples no more than 90 seconds apart count, and both endpoints must have a known power/activity state. Power off counts as known without a heating status; power on requires a recognized heating, idle or fan status. Missing temperature does not erase a known heating interval. Long gaps, unknown states and time after the final observation contribute no duration.

Net warming is the signed temperature change divided by time, weighted across continuous observed heating runs of at least five minutes. Both actual temperature endpoints must be inside the range; partial edge intervals contribute clipped heating/coverage time but no invented temperature delta. Missing temperatures, unknown states and gaps break runs. A negative value means the measured temperature fell during those intervals. These are observed intervals, not a prediction or a full-day energy measurement.

Click **Export CSV…** and choose a file in the native save dialog. The app snapshots the currently displayed range and selected heater/city when clicked, so collection or range changes during the save dialog do not change that export. Saving is atomic; a save error is visible and heater controls/collection continue.

The UTF-8 CSV contains nine columns: `timestamp_utc,source,room_c,target_c,active_target_c,outdoor_c,power_on,mode,heating_status`. UTC ISO 8601 timestamps include milliseconds; rows use CRLF and chronological order, with heater rows before weather rows at equal timestamps. Raw targets remain available, while `active_target_c` is filled only with power on in Auto mode. Missing values are empty; rows are not resampled or gap-filled. There are no device/city IDs, names, addresses or coordinates. No settings/history migration or automatic deletion is performed.


## Local heating estimates and alerts

The controls and History window show **Heating estimate**, learned locally from
this heater's last 30 days, independently of the selected chart range. Completed
Auto heat-ups need an observed start/target change, at least 1 °C initial deficit
and uninterrupted observations through reaching within 0.5 °C of target.
Interrupted sessions do not train the ETA. At least six completed sessions and
three chronological validation sessions are needed; the learned estimate must
outperform the existing warming-rate baseline before any minute range appears.
Validation details show evaluated sessions, coverage and errors. Short history
or weak evidence shows a learning/unavailable status, not a guessed countdown.

Matching uses actual remaining times from similar sessions, with optional
comparable weather from the selected city when enough suitable observations
exist. The UI says whether weather was used. Minute ranges use five-minute
steps and describe the sensor near the heater, not whole-apartment temperature.
A separately checked in-app warning compares temperature rise after 15 minutes
of mostly active heating with comparable past runs; it states cause unknown.
It needs its own sufficient-history replay check and does not send a system
notification. Known disconnects, stale readings, off/non-Auto and unknown state
suppress both features. Restart waits for a fresh observation.

All calculations stay on this computer, use existing history and add no model
service, account, GPU, API key, dependency or database migration. Predictions
never send heater commands, schedule starts, or change targets. They remain
advisory: successful-session selection, a moved heater, ventilation and other
heat sources can make estimates misleading. Raw charts, summaries and CSV
remain measurement-only. See the [algorithm and thresholds](../docs/prediction-design.md).

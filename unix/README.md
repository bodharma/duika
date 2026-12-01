# Duika for Linux and FreeBSD · 1.1.0

Native GTK 3 tray controls for the Philips CX3120: room temperature, explicit power on/off, Auto / 900 W / 1200 W / 2000 W / fan, Auto target temperature (1–37 °C), and 45° oscillation. The tray menu opens a compact controls window. The interface uses Ukrainian labels, matching the macOS app.

Duika finds heaters automatically on startup and retries every 15 seconds after loss of connection. It remembers the selected device's stable identity, checks that identity and the CX3120 model before every command, and confirms each command by reading the device back. Changing mode or temperature never adds a power-on command. If several heaters are found, select the intended device in the window; a missing saved device is never replaced automatically with another heater.

## Ubuntu / Debian source install

Use Ubuntu 24.04+ or Debian 13+ with their system Python (3.12 or newer). GTK bindings must match that Python; an unrelated downloaded Python cannot reuse the system GI extension.

```sh
sudo apt update
sudo apt install git python3-venv python3-pip python3-dev build-essential iproute2 \
  python3-gi gir1.2-gtk-3.0 gir1.2-ayatanaappindicator3-0.1 librsvg2-common

git clone https://github.com/bodharma/duika.git
cd duika/unix
python3 -m venv --system-site-packages .venv
. .venv/bin/activate
python -m pip install --upgrade pip build
python -m build --wheel
python -m pip install dist/duika-1.1.0-py3-none-any.whl
duika
```

Run inside your logged-in desktop session, as your normal user. The dependency on [aioairctrl 0.3.1](https://pypi.org/project/aioairctrl/0.3.1/) supplies encrypted CoAP; GTK and its native bindings come from the OS, following [PyGObject's system-package approach](https://pygobject.gnome.org/getting_started.html).

## FreeBSD source install

Use FreeBSD 15.1 with an existing X11 desktop and notification-area panel (for example Xfce). Run `pkg` as root, then build/run as your desktop user. This path deliberately uses matching Python 3.12 packages:

```sh
pkg install git python312 py312-pip py312-pygobject gtk3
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
python -m pip install dist/duika-1.1.0-py3-none-any.whl
duika
```

The same Python source serves Linux and FreeBSD; FreeBSD interface discovery reads `/sbin/ifconfig -a`. No Linux networking commands are used on FreeBSD.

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
Xvfb :99 -screen 0 1024x768x24 &
DUIKA_XVFB_PID=$!
DISPLAY=:99 dbus-run-session -- duika --self-check
kill "$DUIKA_XVFB_PID"
```

The smoke check constructs both the normal indicator selection and forced X11 fallback, renders actual GTK widgets, clicks every supported control, and checks that disconnected controls are disabled. Xvfb does not verify icon placement in a real desktop panel, a Wayland compositor, LAN reachability, or physical heater behaviour.

## Network and local data

Duika sends local UDP CoAP requests on port 5683. Startup discovery sends sync requests twice to directly attached IPv4 broadcast-capable networks: the full subnet for /24–/30, or only the interface's own /24 portion on a larger network. IPv6-only, routed/VLAN discovery and a heater outside that /24 portion are unsupported. No root privileges, Nmap, cloud service or account is needed. Client isolation and firewalls can block discovery. The Wi-Fi indicator and physical heater safety controls remain the device's responsibility.

Only the selected device ID and last verified IPv4 address are saved, privately with file mode 0600, in `$XDG_CONFIG_HOME/duika/device.json` (default `~/.config/duika/device.json`). Device names, raw state, credentials and telemetry are not recorded. An unreadable/corrupt saved selection stops startup rather than selecting a different heater; remove that local file to choose again. Removing it does not change heater settings.

No real heater write test is part of the build or self-check. Successful synthetic tests establish command mapping and safety checks; hardware, the target LAN and actual Linux/FreeBSD desktop integration must be verified separately.

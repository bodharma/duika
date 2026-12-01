"""GTK controls with an AppIndicator or X11 notification-area icon."""

import argparse
import asyncio
import importlib
import signal
import threading
from datetime import datetime
from pathlib import Path

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GLib, Gtk  # noqa: E402

from . import __version__  # noqa: E402
from .controller import Controller  # noqa: E402
from .core import MODES, HeaterError  # noqa: E402
from .history import History  # noqa: E402
from .history_window import HistoryWindow  # noqa: E402


class Worker:
    def __init__(self):
        self.loop = asyncio.new_event_loop()
        self.thread = threading.Thread(target=self.loop.run_forever, daemon=True)
        self.thread.start()

    def submit(self, coroutine, complete):
        future = asyncio.run_coroutine_threadsafe(coroutine, self.loop)

        def done(result):
            try:
                value = result.result()
                error = None
            except Exception as failure:
                value = None
                error = (
                    str(failure)
                    if isinstance(failure, HeaterError)
                    else "No response. State is unconfirmed; discovery will retry."
                )
            GLib.idle_add(complete, error, value)

        future.add_done_callback(done)

    def stop(self):
        async def cancel():
            tasks = [
                task
                for task in asyncio.all_tasks()
                if task is not asyncio.current_task()
            ]
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

        future = asyncio.run_coroutine_threadsafe(cancel(), self.loop)
        future.add_done_callback(
            lambda _: self.loop.call_soon_threadsafe(self.loop.stop)
        )


class App:
    def __init__(self, controller, *, history=None, status_icon=False, start=True):
        self.controller = controller
        self.history = history if history is not None else History()
        self.history_window = None
        self.history.select_device(controller.device_id)
        self.prediction_timer = None
        self.prediction_deadline = None
        self.prediction_watchdog_timer = None
        self.worker = Worker()
        self.busy = False
        self.rendering = False
        self.closed = False
        self.timer = None
        self.observed_at = None
        self.timer_device_id = None
        self.timer_action_pending = False
        self.window = Gtk.Window(title="Duika")
        self.window.set_default_size(340, 360)
        self.window.set_border_width(20)
        self.window.connect("delete-event", self.hide)
        self.window.add_events(Gdk.EventMask.VISIBILITY_NOTIFY_MASK)
        for event_name in ("focus-in-event", "map-event", "visibility-notify-event"):
            self.window.connect(event_name, self.prediction_event)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        self.window.add(box)
        title = Gtk.Label(label="Duika · Philips CX3120")
        title.get_style_context().add_class("title")
        box.pack_start(title, False, False, 0)
        self.summary = Gtk.Label(label="Searching for heater…")
        self.summary.set_line_wrap(True)
        box.pack_start(self.summary, False, False, 0)
        self.estimate_status = Gtk.Label()
        self.estimate_status.set_line_wrap(True)
        self.estimate_status.set_max_width_chars(42)
        self.estimate_status.set_tooltip_text(
            "Local advisory for the sensor near the heater; no automatic action"
        )
        box.pack_start(self.estimate_status, False, False, 0)
        self.estimate_alert = Gtk.Label()
        self.estimate_alert.set_line_wrap(True)
        self.estimate_alert.set_max_width_chars(42)
        self.estimate_alert.set_no_show_all(True)
        box.pack_start(self.estimate_alert, False, False, 0)
        self.message = Gtk.Label()
        self.message.set_line_wrap(True)
        self.message.set_max_width_chars(42)
        self.message.set_selectable(True)
        box.pack_start(self.message, False, False, 0)
        self.devices = Gtk.ComboBoxText()
        self.devices.set_tooltip_text(
            "Select a heater by its local address and device ID"
        )
        self.devices.connect("changed", self.choose_device)
        box.pack_start(self.devices, False, False, 0)
        self.power = Gtk.Button(label="Turn on")
        self.power.connect(
            "clicked",
            lambda _: self.command("D03102", int(not self.controller.state.power)),
        )
        box.pack_start(self.power, False, False, 0)
        self.mode = Gtk.ComboBoxText()
        for value, label in MODES.items():
            self.mode.append(str(value), label)
        self.mode.set_tooltip_text("Operating mode")
        self.mode.connect("changed", self.change_mode)
        box.pack_start(self.mode, False, False, 0)
        target_row = Gtk.Box(spacing=8)
        target_row.pack_start(Gtk.Label(label="Target °C"), False, False, 0)
        self.target = Gtk.SpinButton.new_with_range(1, 37, 1)
        self.target.set_numeric(True)
        self.target.set_no_show_all(True)
        self.target.set_tooltip_text("Auto target temperature: 1–37 °C")
        target_row.pack_start(self.target, True, True, 0)
        self.unknown_target = Gtk.Label(label="—")
        self.unknown_target.set_no_show_all(True)
        self.unknown_target.set_tooltip_text(
            "The heater did not report a target temperature"
        )
        target_row.pack_start(self.unknown_target, True, True, 0)
        self.apply_target = Gtk.Button(label="Set")
        self.apply_target.connect(
            "clicked", lambda _: self.command("D0310E", self.target.get_value_as_int())
        )
        target_row.pack_start(self.apply_target, False, False, 0)
        box.pack_start(target_row, False, False, 0)
        self.oscillation = Gtk.CheckButton(label="Oscillation · 45°")
        self.oscillation.connect("toggled", self.change_oscillation)
        box.pack_start(self.oscillation, False, False, 0)
        timer_row = Gtk.Box(spacing=8)
        timer_row.pack_start(Gtk.Label(label="Off timer"), False, False, 0)
        self.off_timer = Gtk.ComboBoxText()
        self.off_timer.append("0", "Off")
        for hours in range(1, 13):
            self.off_timer.append(
                str(hours + 1), f"{hours} hour" + ("s" if hours != 1 else "")
            )
        self.off_timer.set_tooltip_text(
            "Requires power on. Setting a timer while off can arm delayed power-on. Other controllers can change device state."
        )
        self.off_timer.connect("changed", self.update_timer_button)
        timer_row.pack_start(self.off_timer, True, True, 0)
        self.apply_timer = Gtk.Button(label="Apply")
        self.apply_timer.connect("clicked", self.apply_off_timer)
        timer_row.pack_start(self.apply_timer, False, False, 0)
        box.pack_start(timer_row, False, False, 0)
        self.timer_status = Gtk.Label()
        self.timer_status.set_line_wrap(True)
        self.timer_status.set_max_width_chars(42)
        box.pack_start(self.timer_status, False, False, 0)
        self.timer_warning = Gtk.Label()
        self.timer_warning.set_line_wrap(True)
        self.timer_warning.set_max_width_chars(42)
        self.timer_warning.set_no_show_all(True)
        box.pack_start(self.timer_warning, False, False, 0)
        actions = Gtk.Box(spacing=8)
        self.search = Gtk.Button(label="Search / refresh")
        self.search.connect("clicked", lambda _: self.refresh(search=True))
        actions.pack_start(self.search, True, True, 0)
        self.history_button = Gtk.Button(label="History")
        self.history_button.connect("clicked", self.open_history)
        actions.pack_start(self.history_button, False, False, 0)
        quit_button = Gtk.Button(label="Quit")
        quit_button.connect("clicked", self.quit)
        actions.pack_start(quit_button, False, False, 0)
        box.pack_start(actions, False, False, 0)
        box.pack_start(
            Gtk.Label(label=f"v{__version__} · local control"), False, False, 0
        )
        self.menu = Gtk.Menu()
        self.menu_summary = Gtk.MenuItem(label="Duika · searching…")
        self.menu_summary.set_sensitive(False)
        self.menu.append(self.menu_summary)
        for label, callback in (
            ("Controls…", self.present),
            ("History…", self.open_history),
            ("Search / refresh", lambda *_: self.refresh(search=True)),
            ("Quit", self.quit),
        ):
            item = Gtk.MenuItem(label=label)
            item.connect("activate", callback)
            self.menu.append(item)
        self.menu.show_all()
        self.indicator = self.tray = None
        icon = str(Path(__file__).with_name("duika.svg"))
        if not status_icon:
            for namespace in ("AyatanaAppIndicator3", "AppIndicator3"):
                try:
                    gi.require_version(namespace, "0.1")
                    indicator = importlib.import_module(f"gi.repository.{namespace}")
                except (ValueError, ImportError):
                    continue
                self.indicator = indicator.Indicator.new(
                    "duika", icon, indicator.IndicatorCategory.HARDWARE
                )
                self.indicator.set_status(indicator.IndicatorStatus.ACTIVE)
                self.indicator.set_menu(self.menu)
                self.indicator.set_title("Duika")
                break
        if self.indicator is None:
            self.tray = Gtk.StatusIcon.new_from_file(icon)
            self.tray.set_title("Duika")
            self.tray.set_visible(True)
            self.tray.connect("activate", self.present)
            self.tray.connect("popup-menu", self.popup)
        self.window.show_all()
        self.render()
        self.prediction_watchdog_timer = GLib.timeout_add(
            1000, self.prediction_watchdog
        )
        if start:
            self.refresh()
            self.collect_weather()
            self.timer = GLib.timeout_add_seconds(15, self.poll)

    def present(self, *_):
        self.render_prediction()
        self.window.show_all()
        self.window.present()

    def hide(self, *_):
        if (
            self.indicator is not None and self.indicator.get_property("connected")
        ) or (self.tray and self.tray.is_embedded()):
            self.window.hide()
        else:
            self.quit()
        return True

    def popup(self, _icon, button, timestamp):
        self.menu.popup(
            None, None, Gtk.StatusIcon.position_menu, self.tray, button, timestamp
        )

    def run(self, coroutine):
        if self.busy or self.closed:
            coroutine.close()
            return
        self.busy = True
        self.message.set_text("Please wait…")
        self.render()
        self.worker.submit(coroutine, self.complete)

    def complete(self, error, _result=None):
        if not self.closed:
            self.busy = False
            self.message.set_text(error or "State confirmed by the heater.")
            if self.controller.state is not None:
                self.observed_at = self.history.clock()
            self.history.record(self.controller.device_id, self.controller.state)
            if self.timer_action_pending and error is None:
                self.timer_device_id = None
            self.timer_action_pending = False
            self.render()
            self.refresh_history()
        return False

    def refresh(self, search=False):
        self.run(self.controller.refresh(search=search))

    def poll(self):
        self.render_prediction()
        self.refresh()
        self.collect_weather()
        return not self.closed

    def open_history(self, *_):
        if self.history_window is None:
            self.history_window = HistoryWindow(self)
        self.history_window.present()

    def refresh_history(self):
        if self.history_window and self.history_window.window.get_visible():
            self.history_window.refresh()

    def collect_weather(self):
        if self.closed:
            return
        history = self.history

        def complete(_error, outcome):
            if not self.closed and self.history is history:
                history.finish_weather(outcome)
                self.render_prediction()
                self.refresh_history()
            return False

        self.worker.submit(history.weather(), complete)

    def render_prediction(self):
        now = self.history.clock()
        prediction = self.history.refresh_prediction_state(now)
        text = "Heating estimate"
        if (
            prediction.lower_minutes is not None
            and prediction.upper_minutes is not None
        ):
            text += f": {prediction.lower_minutes}–{prediction.upper_minutes} min"
        text += "\n" + self.history.prediction_message
        self.estimate_status.set_text(text)
        self.estimate_alert.set_text(
            prediction.alert.message if prediction.alert else ""
        )
        self.estimate_alert.set_visible(prediction.alert is not None)
        if self.history_window is not None:
            self.history_window.render_prediction()
        deadline = self.history.prediction_expires_at
        if prediction.status == "stale":
            deadline = None
        if deadline != self.prediction_deadline:
            if self.prediction_timer is not None:
                GLib.source_remove(self.prediction_timer)
                self.prediction_timer = None
            self.prediction_deadline = deadline
            if deadline is not None:
                self.prediction_timer = GLib.timeout_add(
                    max(1, int((deadline - now) * 1000) + 1), self.expire_prediction
                )

    def prediction_event(self, *_):
        if not self.closed:
            self.render_prediction()
        return False

    def prediction_watchdog(self):
        if self.closed:
            return False
        self.render_prediction()
        return True

    def expire_prediction(self):
        self.prediction_timer = None
        self.prediction_deadline = None
        if not self.closed:
            self.render_prediction()
        return False

    def choose_device(self, widget):
        if (
            not self.rendering
            and not self.busy
            and not self.closed
            and widget.get_active_id()
        ):
            self.history.select_device(widget.get_active_id())
            self.run(self.controller.select(widget.get_active_id()))

    def change_mode(self, widget):
        if not self.rendering and widget.get_active_id():
            self.command("D0310C", int(widget.get_active_id()))

    def change_oscillation(self, widget):
        if not self.rendering:
            self.command("D0320F", 45 if widget.get_active() else 0)

    def update_timer_button(self, *_):
        state = self.controller.state
        ready = (
            state is not None
            and not self.busy
            and state.power
            and state.timer is not None
            and state.remaining is not None
            and not (state.timer != 0 and state.remaining <= 1)
        )
        self.apply_timer.set_sensitive(
            ready and self.off_timer.get_active_id() is not None
        )

    def apply_off_timer(self, *_):
        if (
            self.apply_timer.get_sensitive()
            and self.off_timer.get_active_id() is not None
        ):
            self.command("D03110", int(self.off_timer.get_active_id()))

    def command(self, key, value):
        if key == "D03110" and not self.busy and not self.closed:
            self.timer_action_pending = True
        self.run(self.controller.command(key, value))

    def render(self):
        self.rendering = True
        try:
            state = self.controller.state
            connected = state is not None
            ready = connected and not self.busy
            self.power.set_sensitive(ready)
            self.mode.set_sensitive(ready)
            self.oscillation.set_sensitive(ready and state.oscillation is not None)
            target_known = connected and state.target is not None
            auto = ready and state.mode == 0 and target_known
            self.target.set_sensitive(auto)
            self.target.set_visible(target_known)
            self.unknown_target.set_visible(not target_known)
            self.apply_target.set_sensitive(auto)
            timer_known = (
                connected and state.timer is not None and state.remaining is not None
            )
            near_expiry = timer_known and state.timer != 0 and state.remaining <= 1
            self.off_timer.set_sensitive(
                ready and state.power and timer_known and not near_expiry
            )
            if timer_known and self.timer_device_id != state.device_id:
                self.off_timer.set_active_id(str(state.timer))
                self.timer_device_id = state.device_id
            self.update_timer_button()
            if timer_known:
                setting = (
                    "Off"
                    if state.timer == 0
                    else "code 1"
                    if state.timer == 1
                    else f"{state.timer - 1} hour" + ("s" if state.timer != 2 else "")
                )
                observed = (
                    datetime.fromtimestamp(self.observed_at)
                    .astimezone()
                    .strftime("%d %b %H:%M:%S %Z")
                    if self.observed_at is not None
                    else "not observed yet"
                )
                detail = f"Device timer: {setting} · {state.remaining} min remaining · observed {observed}."
                if not state.power:
                    detail += " Changes require power on; a timer set while off can arm delayed power-on."
                elif near_expiry:
                    detail += " Timer is near expiry; wait for a fresh observation."
            else:
                detail = "Timer unavailable: waiting for known device timer readings."
            self.timer_status.set_text(detail)
            warnings = []
            if self.controller.timer_uncertain:
                warnings.append(
                    "Timer outcome is uncertain. Check the reported timer before changing it."
                )
            if self.controller.timer_warning_save_failed:
                warnings.append(
                    "Timer warning could not be saved; it may not survive restart."
                )
            self.timer_warning.set_text(" ".join(warnings))
            self.timer_warning.set_visible(bool(warnings))
            self.search.set_sensitive(not self.busy)
            self.devices.set_sensitive(not self.busy and bool(self.controller.devices))
            self.devices.remove_all()
            for host, device in self.controller.devices:
                self.devices.append(device.device_id, f"{host} · {device.device_id}")
            self.devices.set_active_id(self.controller.device_id)
            temperature = (
                f"{state.temperature:.1f} °C"
                if connected and state.temperature is not None
                else "— °C"
            )
            activity = state.activity if connected else "Disconnected"
            summary = f"{temperature} · {activity}"
            self.summary.set_text(summary)
            self.menu_summary.set_label(summary)
            if self.indicator:
                self.indicator.set_label(temperature, "100.0 °C")
            if self.tray:
                self.tray.set_tooltip_text(f"Duika · {summary}")
            if target_known:
                self.target.set_value(state.target)
            if state:
                self.power.set_label("Turn off" if state.power else "Turn on")
                self.mode.set_active_id(
                    str(state.mode) if state.mode is not None else None
                )
                self.oscillation.set_active(state.oscillation is True)
            self.render_prediction()
        finally:
            self.rendering = False

    def quit(self, *_):
        if self.closed:
            return
        self.closed = True
        if self.timer:
            GLib.source_remove(self.timer)
        if self.prediction_timer is not None:
            GLib.source_remove(self.prediction_timer)
            self.prediction_timer = None
        if self.prediction_watchdog_timer is not None:
            GLib.source_remove(self.prediction_watchdog_timer)
            self.prediction_watchdog_timer = None
        if self.tray:
            self.tray.set_visible(False)
        self.window.destroy()
        if self.history_window:
            self.history_window.window.destroy()
        self.worker.stop()
        if Gtk.main_level():
            Gtk.main_quit()


def main():
    parser = argparse.ArgumentParser(
        description="Duika Linux / FreeBSD tray controller"
    )
    parser.add_argument("--version", action="version", version=__version__)
    parser.add_argument(
        "--self-check",
        action="store_true",
        help="exercise real GTK controls with synthetic data; no network",
    )
    args = parser.parse_args()
    if not Gtk.init_check()[0]:
        parser.exit(
            1,
            "GTK cannot open a display. Run in a desktop session or use Xvfb for --self-check.\n",
        )
    if args.self_check:
        from .selfcheck import run

        run()
        return
    try:
        app = App(Controller())
    except HeaterError as error:
        parser.exit(1, f"{error}\n")
    GLib.unix_signal_add(
        GLib.PRIORITY_DEFAULT, signal.SIGINT, lambda: app.quit() or False
    )
    GLib.unix_signal_add(
        GLib.PRIORITY_DEFAULT, signal.SIGTERM, lambda: app.quit() or False
    )
    Gtk.main()

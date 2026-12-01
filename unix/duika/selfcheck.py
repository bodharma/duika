"""Headless smoke test using the actual GTK controls and synthetic state only."""

import csv
import io
import os
import tempfile
import threading
import time
from dataclasses import replace
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from .app import App
from gi.repository import Gdk, GLib, Gtk

from .analysis import csv_data
from .core import HeaterError, Snapshot, command_values
from .history import RANGES, History, HistoryStore
from .weather import City, Observation


class SyntheticController:
    def __init__(self):
        self.state = Snapshot(
            "synthetic-heater",
            "CX3120/00",
            False,
            0,
            20,
            21.5,
            False,
            -16,
            timer=0,
            remaining=0,
        )
        self.device_id = self.state.device_id
        self.devices = [("192.0.2.10", self.state)]
        self.commands = []
        self.timer_uncertain = False
        self.timer_warning_save_failed = False

    async def refresh(self, search=False):
        if (
            self.state is not None
            and self.state.timer == 0
            and self.state.remaining == 0
        ):
            self.timer_uncertain = False
        return self.state

    async def select(self, device_id):
        assert device_id == self.device_id
        return self.state

    async def command(self, key, value):
        command_values(key, value)
        if key == "D03110":
            if (
                not self.state.power
                or self.state.timer is None
                or self.state.remaining is None
            ):
                raise HeaterError(
                    "Off timer requires power on and known timer readings."
                )
            if value == 0 and self.state.timer == 0 and self.state.remaining == 0:
                return self.state
            if self.state.timer != 0 and self.state.remaining <= 1:
                raise HeaterError("Timer is near expiry.")
            self.timer_uncertain = False
            self.commands.append((key, value))
            self.state = replace(
                self.state, timer=value, remaining=0 if value == 0 else (value - 1) * 60
            )
            return self.state
        self.commands.append((key, value))
        field = {
            "D03102": "power",
            "D0310C": "mode",
            "D0310E": "target",
            "D0320F": "oscillation",
        }[key]
        self.state = replace(
            self.state, **{field: bool(value) if key in ("D03102", "D0320F") else value}
        )
        return self.state


def settle(app):
    deadline = time.monotonic() + 3
    context = GLib.MainContext.default()
    while app.busy and time.monotonic() < deadline:
        while context.pending():
            context.iteration(False)
        time.sleep(0.005)
    assert not app.busy, "GTK action did not finish"
    while context.pending():
        context.iteration(False)


class SyntheticWeather:
    def __init__(self, clock):
        self.clock = clock
        self.calls = []
        self.cities = [
            City("synthetic-city-a", "Synthetic Place", "Region A", "Country A", 0, 0),
            City("synthetic-city-b", "Synthetic Place", "Region B", "Country B", 1, 1),
        ]

    def search(self, _query):
        return self.cities

    def current(self, city):
        self.calls.append(city.id)
        return Observation(self.clock(), 8 if city.id == self.cities[0].id else -11)


def wait_until(predicate, message):
    deadline = time.monotonic() + 3
    context = GLib.MainContext.default()
    while not predicate() and time.monotonic() < deadline:
        while context.pending():
            context.iteration(False)
        time.sleep(0.005)
    assert predicate(), message
    while context.pending():
        context.iteration(False)


def check_timer(app):
    controller = app.controller
    initial = controller.state
    before = list(controller.commands)
    controller.state = replace(initial, timer=2, remaining=60)
    controller.timer_uncertain = True
    app.render()
    assert (
        app.timer_warning.get_visible() and "uncertain" in app.timer_warning.get_text()
    )
    app.refresh()
    settle(app)
    assert (
        app.timer_warning.get_visible()
    ), "A normal poll must retain timer uncertainty"
    controller.state = initial
    app.refresh()
    settle(app)
    assert (
        not app.timer_warning.get_visible()
    ), "A verified 0/0 reading clears timer uncertainty"
    controller.state = replace(initial, power=False, timer=2, remaining=60)
    app.render()
    assert not app.off_timer.get_sensitive() and not app.apply_timer.get_sensitive()
    assert "60 min remaining" in app.timer_status.get_text()
    assert "delayed power-on" in app.timer_status.get_text()
    app.apply_timer.clicked()
    assert controller.commands == before
    controller.state = replace(initial, timer=None, remaining=None)
    app.render()
    assert not app.off_timer.get_sensitive() and not app.apply_timer.get_sensitive()
    controller.state = replace(initial, timer=1, remaining=17)
    app.render()
    assert "17 min remaining" in app.timer_status.get_text()
    assert "30 minutes" not in app.timer_status.get_text()
    controller.state = replace(initial, timer=2, remaining=1)
    app.render()
    assert not app.off_timer.get_sensitive() and not app.apply_timer.get_sensitive()
    app.apply_timer.clicked()
    assert controller.commands == before
    controller.state = initial
    app.render()
    app.off_timer.set_active_id("2")
    assert controller.commands == before, "Selecting a timer must not send it"
    app.refresh()
    settle(app)
    assert (
        app.off_timer.get_active_id() == "2"
    ), "A poll must preserve the pending one-hour selection"
    assert controller.commands == before
    controller.timer_uncertain = True
    app.render()
    app.apply_timer.clicked()
    settle(app)
    assert (
        not app.timer_warning.get_visible()
    ), "A confirmed explicit timer action clears uncertainty"
    assert (
        controller.state.timer,
        controller.state.remaining,
        controller.state.power,
    ) == (2, 60, True)
    assert "observed" in app.timer_status.get_text()
    app.off_timer.set_active_id("0")
    app.apply_timer.clicked()
    settle(app)
    assert (
        controller.state.timer,
        controller.state.remaining,
        controller.state.power,
    ) == (0, 0, True)
    assert controller.commands[len(before) :] == [("D03110", 2), ("D03110", 0)]
    app.apply_timer.clicked()
    settle(app)
    assert (
        len(controller.commands) == len(before) + 2
    ), "Canceling a clear timer must not write"


def check_export(window, app, at):
    expected = csv_data(tuple(window.room), tuple(window.outdoor))
    original_new = Gtk.FileChooserNative.new
    with tempfile.TemporaryDirectory() as directory:

        def create_dialog(*arguments):
            dialog = original_new(*arguments)
            dialog.set_current_folder(directory)

            def accept():
                # The data must remain the click-time snapshot while collection/range changes.
                at[0] += 1
                window.ranges.set_active_id("12")
                dialog.emit("response", Gtk.ResponseType.ACCEPT)
                return False

            GLib.timeout_add(100, accept)
            return dialog

        with patch(
            "duika.history_window.Gtk.FileChooserNative.new", side_effect=create_dialog
        ):
            window.export_button.clicked()
        exported = Path(directory) / "duika-history.csv"
        assert (
            exported.read_bytes() == expected
        ), "Export must snapshot displayed sources/range at click"
        rows = list(csv.reader(io.StringIO(exported.read_text())))
        assert all(len(row) == 9 for row in rows)
        assert "CSV saved" in window.export_status.get_text()
        path = exported
        before = path.read_bytes()
        with (
            patch(
                "duika.history_window.Gtk.FileChooserNative.new",
                side_effect=create_dialog,
            ),
            patch(
                "duika.history_window.write_csv",
                side_effect=OSError("synthetic save failure"),
            ),
        ):
            window.export_button.clicked()
        assert "Could not save" in window.export_status.get_text()
        assert app.power.get_sensitive() and path.read_bytes() == before
    window.ranges.set_active_id("3")


def check_history(app, at, provider, image_path=None):
    import cairo

    state = app.controller.state
    store = app.history.store
    now = at[0]
    for offset in range(168, 3, -1):
        store.room(
            state.device_id,
            now - offset * 3600,
            replace(state, temperature=19 + (offset % 6) / 3),
        )
    for minute in range(180, 0, -1):
        sample = replace(
            state,
            temperature=20 + (minute % 30) / 15,
            target=22 if minute > 60 else 23,
            power=minute % 40 < 30,
            heating=(65, -16, 0, None)[(minute // 15) % 4],
        )
        if 50 <= minute <= 55:
            sample = None
        elif minute % 37 == 0:
            sample = replace(sample, temperature=None, target=None)
        store.room(state.device_id, now - minute * 60, sample)
    for city in provider.cities:
        for offset in range(168 * 4, 0, -1):
            store.outdoor(
                city.id,
                Observation(
                    now - offset * 900, 8 if city.id == provider.cities[0].id else -10
                ),
            )
    app.history_button.clicked()
    window = app.history_window
    assert window.window.get_visible() and window.hours == 3
    assert window.window.get_title() == "Duika · Temperature history"
    assert [label for _hours, label in RANGES] == [
        "3 hours",
        "12 hours",
        "24 hours",
        "3 days",
        "7 days",
    ]
    assert app.history.city is None and not window.outdoor
    for hours, _label in RANGES:
        window.ranges.set_active_id(str(hours))
        settle(app)
        assert window.hours == hours and window.end - window.start == hours * 3600
        surface = cairo.ImageSurface(
            cairo.FORMAT_ARGB32,
            max(580, window.canvas.get_allocated_width()),
            max(360, window.canvas.get_allocated_height()),
        )
        window.draw(window.canvas, cairo.Context(surface))
        assert window.room
        assert (
            len(window.daily_rows) >= 1
            and "Known coverage" in window.summary.get_text()
        )
    window.ranges.set_active_id("3")
    window.query.set_text("Synthetic Place")
    window.query.emit("activate")
    wait_until(lambda: len(window.results) == 2, "Mock city search did not finish")
    window.cities.set_active_id(provider.cities[0].id)
    wait_until(
        lambda: (
            provider.cities[0].id in provider.calls and not app.history.weather_busy
        ),
        "Mock weather did not finish",
    )
    window.cities.set_active_id(provider.cities[1].id)
    wait_until(
        lambda: (
            provider.cities[1].id in provider.calls and not app.history.weather_busy
        ),
        "City change did not finish",
    )
    window.refresh()
    assert app.history.store.selected_city() == provider.cities[1]
    assert window.outdoor and all(value < 0 for _at, value in window.outdoor)
    assert "Open-Meteo" in window.status.get_text()
    assert window.duration_text(30) == "30s" and window.duration_text(3900) == "1h 5m"
    sample = next(row for row in window.room if row.temperature is None)
    pointer_x = 62 + (sample.timestamp - window.start) / (window.end - window.start) * (
        window.canvas.get_allocated_width() - 82
    )
    window.hover(window.canvas, SimpleNamespace(x=pointer_x))
    observed = (
        datetime.fromtimestamp(sample.timestamp)
        .astimezone()
        .isoformat(sep=" ", timespec="milliseconds")
    )
    assert (
        f"Room {observed}: —" in window.hover_label.get_text()
    ), "Hover must retain the nearest missing observation"
    assert "Outdoors" in window.hover_label.get_text()
    check_export(window, app, at)
    now = at[0]
    surface = cairo.ImageSurface(
        cairo.FORMAT_ARGB32,
        max(580, window.canvas.get_allocated_width()),
        max(360, window.canvas.get_allocated_height()),
    )
    window.draw(window.canvas, cairo.Context(surface))
    if image_path:
        surface.write_to_png(image_path)
    window.window.close()
    wait_until(
        lambda: not window.window.get_visible(), "History close did not hide window"
    )
    app.window.hide()
    before = len(store.rows("room", state.device_id, now - 168 * 3600, now))
    at[0] += 61
    app.poll()
    settle(app)
    assert (
        len(store.rows("room", state.device_id, now - 168 * 3600, at[0])) == before + 1
    )
    assert not window.window.get_visible() and not app.window.get_visible()
    app.menu.get_children()[2].activate()
    assert window.window.get_visible(), "Tray History action did not reopen window"


def check_predictions(app, at):
    original_history = app.history
    original_state = app.controller.state
    window = app.history_window
    now = at[0]
    provider = SyntheticWeather(lambda: at[0])

    def value_at(knots, minute):
        for (left, low), (right, high) in zip(knots, knots[1:]):
            if left <= minute <= right:
                return low + (high - low) * (minute - left) / (right - left)
        return knots[-1][1]

    with tempfile.TemporaryDirectory() as directory:

        def install(name, completed, knots, live_minutes, live_knots):
            store = HistoryStore(Path(directory) / (name + ".sqlite3"))
            live_start = at[0] - live_minutes * 60
            base = replace(original_state, power=True, mode=0, target=22, heating=65)
            for index in range(completed, 0, -1):
                start = live_start - index * 86400
                store.room(
                    base.device_id,
                    start - 60,
                    replace(base, power=False, temperature=20),
                )
                for minute in range(knots[-1][0] + 1):
                    store.room(
                        base.device_id,
                        start + minute * 60,
                        replace(base, temperature=value_at(knots, minute)),
                    )
                store.room(
                    base.device_id,
                    start + (knots[-1][0] + 1) * 60,
                    replace(base, power=False, temperature=knots[-1][1]),
                )
            store.room(
                base.device_id,
                live_start - 60,
                replace(base, power=False, temperature=live_knots[0][1]),
            )
            for minute in range(live_minutes + 1):
                store.room(
                    base.device_id,
                    live_start + minute * 60,
                    replace(base, temperature=value_at(live_knots, minute)),
                )
            history = History(store, provider, clock=lambda: at[0])
            history.select_device(base.device_id)
            current = replace(base, temperature=value_at(live_knots, live_minutes))
            history.record(base.device_id, current)
            app.history = history
            app.controller.state = current
            window.history = history
            app.render()
            window.refresh()
            return history

        try:
            history = install(
                "learning", 0, [[0, 20], [25, 21.5]], 0, [[0, 20], [1, 20]]
            )
            assert history.prediction.status == "learning"
            assert app.estimate_status.get_text().count("completed heat-ups") == 1
            nonlinear = [[0, 20], [10, 21], [24, 21.4], [25, 21.5]]
            history = install("available", 6, nonlinear, 10, nonlinear)
            assert history.prediction.status == "available"
            assert "15–25 min" in app.estimate_status.get_text()
            assert "15–25 min" in window.prediction_status.get_text()
            derive = Mock(wraps=history.predictor)
            history.predictor = derive
            for hours, _label in RANGES:
                window.ranges.set_active_id(str(hours))
                settle(app)
            window.hover(window.canvas, SimpleNamespace(x=62))
            derive.assert_not_called()
            at[0] += 15
            current = replace(app.controller.state, temperature=20.9)
            app.controller.state = current
            history.record(current.device_id, current)
            derive.assert_not_called()
            at[0] += 15
            current = replace(app.controller.state, temperature=21.6)
            app.controller.state = current
            history.record(current.device_id, current)
            app.render_prediction()
            assert history.prediction.status == "nearTarget"
            assert "15–25 min" not in app.estimate_status.get_text()
            assert (
                history.prediction.alert is None
                and not window.prediction_alert.get_visible()
            )
            assert (
                derive.call_count == 1
            ), "The real first near-target observation must be recorded"

            history = install("events", 6, nonlinear, 10, nonlinear)
            derive = Mock(wraps=history.predictor)
            history.predictor = derive
            for surface in (app.window, window.window):
                for signal, event_type in (
                    ("focus-in-event", Gdk.EventType.FOCUS_CHANGE),
                    ("map-event", Gdk.EventType.MAP),
                    ("visibility-notify-event", Gdk.EventType.VISIBILITY_NOTIFY),
                ):
                    history.record(app.controller.device_id, app.controller.state)
                    app.render_prediction()
                    assert history.prediction.status == "available"
                    before = derive.call_count
                    at[0] += 91
                    surface.emit(signal, Gdk.Event.new(event_type))
                    assert (
                        history.prediction.status == "stale"
                    ), f"{signal} must refresh stale visibility"
                    assert derive.call_count == before

            # Exercise the actual GLib expiry source across the inclusive 90s boundary.
            deadline = history.prediction_expires_at
            if app.prediction_timer is not None:
                GLib.source_remove(app.prediction_timer)
            app.prediction_timer = app.prediction_deadline = None
            clock_calls = [0]

            def crossing_clock():
                clock_calls[0] += 1
                return deadline - 0.001 if clock_calls[0] == 1 else deadline + 0.001

            history.clock = crossing_clock
            app.render_prediction()
            assert clock_calls[0] == 1 and app.prediction_timer is not None
            wait_until(
                lambda: history.prediction.status == "stale",
                "Cross-boundary GLib expiry did not fire",
            )
            history.clock = lambda: deadline
            app.render_prediction()
            assert (
                history.prediction.status == "available"
                and app.prediction_timer is not None
            )
            history.clock = lambda: deadline + 0.001
            wait_until(
                lambda: history.prediction.status == "stale",
                "Inclusive-boundary GLib expiry did not fire",
            )
            history.clock = lambda: at[0]
            history.record(app.controller.device_id, app.controller.state)
            app.render_prediction()
            assert history.prediction.status == "available"

            # The independent watchdog must work while the weather await is pending.
            entered, release = threading.Event(), threading.Event()

            def pending_weather(_city):
                entered.set()
                if not release.wait(3):
                    raise TimeoutError("synthetic release timeout")
                return Observation(at[0], 8)

            history.provider = SimpleNamespace(current=pending_weather)
            history.choose_city(provider.cities[0])
            app.collect_weather()
            wait_until(entered.is_set, "Synthetic weather did not start")
            try:
                before = derive.call_count
                at[0] += 91
                wait_until(
                    lambda: history.prediction.status == "stale",
                    "Independent stale watchdog did not fire during pending weather",
                )
                assert "stale" in app.estimate_status.get_text().lower()
                assert "stale" in window.prediction_status.get_text().lower()
                assert derive.call_count == before
            finally:
                release.set()
                wait_until(
                    lambda: not history.weather_busy, "Synthetic weather did not finish"
                )

            linear = [[0, 20], [30, 21.5]]
            history = install("slow", 10, linear, 15, [[0, 20], [15, 20]])
            assert (
                history.prediction.status == "validationFailed"
                and history.prediction.alert is not None
            )
            assert (
                app.estimate_alert.get_visible()
                and "slower" in app.estimate_alert.get_text()
            )
            assert (
                window.prediction_alert.get_visible()
                and "baseline" in window.prediction_details.get_text()
            )
            at[0] += 15
            current = replace(app.controller.state, temperature=21.6)
            app.controller.state = current
            history.record(current.device_id, current)
            app.render_prediction()
            assert (
                history.prediction.status == "nearTarget"
                and history.prediction.alert is not None
            )
            assert (
                app.estimate_alert.get_visible()
                and window.prediction_alert.get_visible()
            )
            history.record(app.controller.device_id, None)
            app.render_prediction()
            assert history.prediction.status == "offline"
            assert (
                not app.estimate_alert.get_visible()
                and not window.prediction_alert.get_visible()
            )
            history.record(
                app.controller.device_id,
                replace(app.controller.state, temperature=None),
            )
            app.render_prediction()
            assert (
                history.prediction.status == "unknown"
                and history.prediction.alert is None
            )
            assert at[0] >= now
        finally:
            app.history = original_history
            app.controller.state = original_state
            window.history = original_history
            window.ranges.set_active_id("3")
            app.render()
            window.refresh()


def run():
    for status_icon in (False, True):
        controller = SyntheticController()
        temporary = tempfile.TemporaryDirectory()
        at = [1_800_000_000.0]
        provider = SyntheticWeather(lambda: at[0])
        history = History(
            HistoryStore(Path(temporary.name) / "history.sqlite3"),
            provider,
            clock=lambda: at[0],
        )
        app = App(controller, history=history, status_icon=status_icon, start=False)
        try:
            assert app.window.get_visible()
            assert app.window.get_title() == "Duika"
            assert app.history_button.get_label() == "History"
            assert app.apply_target.get_label() == "Set"
            assert len(app.menu.get_children()) == 5
            assert app.power.get_sensitive() and app.apply_target.get_sensitive()
            assert not controller.commands, "Rendering must never control a heater"
            app.refresh()
            settle(app)
            app.power.clicked()
            settle(app)
            assert controller.state.power
            app.mode.set_active_id("66")
            settle(app)
            assert controller.state.mode == 66 and not app.target.get_sensitive()
            app.mode.set_active_id("0")
            settle(app)
            app.target.set_value(23)
            app.apply_target.clicked()
            settle(app)
            assert controller.state.target == 23
            app.oscillation.set_active(True)
            settle(app)
            assert controller.state.oscillation
            assert controller.commands == [
                ("D03102", 1),
                ("D0310C", 66),
                ("D0310C", 0),
                ("D0310E", 23),
                ("D0320F", 45),
            ]
            controller.state = replace(controller.state, target=None)
            app.render()
            assert (
                not app.target.get_sensitive() and not app.apply_target.get_sensitive()
            )
            app.present()
            settle(app)
            assert not app.target.get_visible() and app.unknown_target.get_visible()
            assert (
                app.unknown_target.get_text() == "—"
            ), "Unknown target must not display a made-up temperature"
            assert len(controller.commands) == 5
            controller.state = replace(controller.state, target=23)
            app.render()
            settle(app)
            assert app.target.get_visible() and not app.unknown_target.get_visible()
            assert app.target.get_value_as_int() == 23
            check_timer(app)
            check_history(
                app,
                at,
                provider,
                os.environ.get("DUIKA_SELF_CHECK_IMAGE") if not status_icon else None,
            )
            check_predictions(app, at)
            controller.state = None
            app.history.record(controller.device_id, None)
            app.render()
            assert not app.power.get_sensitive() and not app.mode.get_sensitive()
            assert (
                not app.oscillation.get_sensitive()
                and not app.apply_target.get_sensitive()
            )
        finally:
            app.quit()
            app.worker.thread.join(timeout=3)
            assert not app.worker.thread.is_alive()
            temporary.cleanup()
    print(
        "GTK smoke passed: indicator selection, X11 fallback, all controls, timer guards/apply/cancel, history hover/insights/CSV/Cairo, cached local predictions/independent alert/expiry, five ranges, city isolation, closed-window collection, offline safety; no network."
    )

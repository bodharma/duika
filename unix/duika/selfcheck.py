"""Headless smoke test using the actual GTK controls and synthetic state only."""

import os
import tempfile
import time
from dataclasses import replace
from pathlib import Path

from gi.repository import GLib

from .app import App
from .core import Snapshot, command_values
from .history import RANGES, History, HistoryStore
from .weather import City, Observation


class SyntheticController:
    def __init__(self):
        self.state = Snapshot(
            "synthetic-heater", "CX3120/00", False, 0, 20, 21.5, False, -16
        )
        self.device_id = self.state.device_id
        self.devices = [("192.0.2.10", self.state)]
        self.commands = []

    async def refresh(self, search=False):
        return self.state

    async def select(self, device_id):
        assert device_id == self.device_id
        return self.state

    async def command(self, key, value):
        command_values(key, value)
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
            assert app.unknown_target.get_text() == "—", (
                "Unknown target must not display a made-up temperature"
            )
            assert len(controller.commands) == 5
            controller.state = replace(controller.state, target=23)
            app.render()
            settle(app)
            assert app.target.get_visible() and not app.unknown_target.get_visible()
            assert app.target.get_value_as_int() == 23
            check_history(
                app,
                at,
                provider,
                os.environ.get("DUIKA_SELF_CHECK_IMAGE") if not status_icon else None,
            )
            controller.state = None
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
        "GTK smoke passed: indicator selection, X11 fallback, all controls, history/Cairo, five ranges, city isolation, closed-window collection, offline safety; no network."
    )

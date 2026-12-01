"""Headless smoke test using the actual GTK controls and synthetic state only."""

import time
from dataclasses import replace

from gi.repository import GLib

from .app import App
from .core import Snapshot, command_values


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


def run():
    for status_icon in (False, True):
        controller = SyntheticController()
        app = App(controller, status_icon=status_icon, start=False)
        try:
            assert app.window.get_visible()
            assert len(app.menu.get_children()) == 4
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
    print(
        "GTK smoke passed: indicator selection, X11 fallback, all controls, offline safety; no network."
    )

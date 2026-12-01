"""Remember one heater's identity and recover safely after address changes."""

import ipaddress
import json
import os
import tempfile
from pathlib import Path

from .core import HeaterClient, HeaterError, TimerUncertainError
from .discovery import discover


def settings_path():
    return (
        Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
        / "duika"
        / "device.json"
    )


def load_device(path):
    try:
        data = json.loads(path.read_text())
    except FileNotFoundError:
        return None, None
    except (OSError, ValueError) as error:
        raise HeaterError("Could not read the saved heater selection.") from error
    if (
        not isinstance(data, dict)
        or not isinstance(data.get("device_id"), str)
        or not data["device_id"].strip()
    ):
        raise HeaterError("The saved heater selection is invalid.")
    try:
        host = str(ipaddress.IPv4Address(data.get("host")))
    except (ValueError, TypeError) as error:
        raise HeaterError("The saved heater address is invalid.") from error
    return data["device_id"], host


def save_json(path, data):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=".settings-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w") as output:
            json.dump(data, output)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def save_device(path, device_id, host):
    save_json(path, {"device_id": device_id, "host": host})


def load_timer_warnings(path, device_id):
    try:
        value = json.loads(path.read_text())
    except FileNotFoundError:
        return {}, False
    except (OSError, ValueError):
        value = True
    if isinstance(value, dict) and all(
        isinstance(key, str) and key.strip() and type(flag) is bool
        for key, flag in value.items()
    ):
        return value, False
    # Bind the earlier boolean preference to its saved identity before any switch.
    flag = value if type(value) is bool else True
    return ({device_id: flag} if device_id is not None else {}), True


class Controller:
    def __init__(self, path=None, finder=discover, client=HeaterClient):
        self.path = path if path is not None else settings_path()
        self.device_id, self.host = load_device(self.path)
        self.timer_warning_path = self.path.with_name("timer-warning.json")
        self.timer_warnings, migrate_warning = load_timer_warnings(
            self.timer_warning_path, self.device_id
        )
        self.timer_warning_save_failed = False
        if migrate_warning:
            self._save_timer_warnings()
        self.finder, self.client = finder, client
        self.state = None
        self.devices = []

    @property
    def timer_uncertain(self):
        return self.timer_warnings.get(self.device_id, False)

    def _save_timer_warnings(self):
        try:
            save_json(self.timer_warning_path, self.timer_warnings)
            self.timer_warning_save_failed = False
        except OSError:
            self.timer_warning_save_failed = True

    def _set_timer_uncertain(self, value, device_id):
        self.timer_warnings[device_id] = value
        self._save_timer_warnings()

    def _observe_timer(self, state, confirmed_action=False):
        if self.timer_warnings.get(state.device_id, False) and (
            confirmed_action or (state.timer == 0 and state.remaining == 0)
        ):
            self._set_timer_uncertain(False, state.device_id)
        elif self.timer_warning_save_failed:
            self._save_timer_warnings()

    def _remember(self, host, state):
        save_device(self.path, state.device_id, host)
        self.device_id, self.host, self.state = state.device_id, host, state
        self._observe_timer(state)

    async def refresh(self, search=False):
        self.state = None
        if self.host and not search:
            try:
                state = await self.client(self.host, self.device_id).read()
            except Exception:
                pass
            else:
                self._remember(self.host, state)
                return state
        self.devices = await self.finder()
        matches = [
            (host, state)
            for host, state in self.devices
            if state.device_id == self.device_id
        ]
        if self.device_id is None and len(self.devices) == 1:
            matches = self.devices
        if len(matches) == 1:
            self._remember(*matches[0])
            return self.state
        if self.device_id is not None:
            raise HeaterError(
                "The saved heater is unavailable. Discovery will retry automatically."
            )
        if self.devices:
            raise HeaterError("Several heaters found. Select your heater.")
        raise HeaterError(
            "No heater found. Check its power and that it is on the same Wi-Fi network."
        )

    async def select(self, device_id):
        matches = [
            (host, state)
            for host, state in self.devices
            if state.device_id == device_id
        ]
        if len(matches) != 1:
            raise HeaterError("This heater selection is no longer valid. Search again.")
        host, _ = matches[0]
        self.state = None
        state = await self.client(host, device_id).read()
        self._remember(host, state)
        return state

    async def command(self, key, value):
        if self.state is None or self.host is None or self.device_id is None:
            raise HeaterError("Heater disconnected. Wait for discovery.")
        origin_id = self.device_id
        self.state = None
        try:
            self.state = await self.client(self.host, origin_id).command(key, value)
        except TimerUncertainError:
            self._set_timer_uncertain(True, origin_id)
            raise
        self._observe_timer(self.state, confirmed_action=key == "D03110")
        return self.state

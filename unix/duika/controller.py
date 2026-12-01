"""Remember one heater's identity and recover safely after address changes."""

import ipaddress
import json
import os
import tempfile
from pathlib import Path

from .core import HeaterClient, HeaterError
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


def save_device(path, device_id, host):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=".device-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w") as output:
            json.dump({"device_id": device_id, "host": host}, output)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


class Controller:
    def __init__(self, path=None, finder=discover, client=HeaterClient):
        self.path = path if path is not None else settings_path()
        self.device_id, self.host = load_device(self.path)
        self.finder, self.client = finder, client
        self.state = None
        self.devices = []

    def _remember(self, host, state):
        save_device(self.path, state.device_id, host)
        self.device_id, self.host, self.state = state.device_id, host, state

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
        self.state = None
        self.state = await self.client(self.host, self.device_id).command(key, value)
        return self.state

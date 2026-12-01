"""Validated device state and bounded encrypted CoAP operations."""

import asyncio
import re
from dataclasses import dataclass

MODES = {
    0: "Auto",
    66: "Low · 900 W",
    67: "Medium · 1200 W",
    65: "High · 2000 W",
    -127: "Fan",
}
TIMEOUT = 6


class HeaterError(Exception):
    """A safe, user-facing failure."""


class TimerUncertainError(HeaterError):
    """A timer write was attempted but its outcome is not confirmed."""

    def __init__(self, reason):
        self.reason = reason
        super().__init__(f"Timer outcome is uncertain: {reason}")


def integer(value):
    if type(value) is int:
        return value
    if isinstance(value, str) and re.fullmatch(r"-?[0-9]+", value):
        return int(value)
    return None


@dataclass(frozen=True)
class Snapshot:
    device_id: str
    model: str
    power: bool
    mode: int | None
    target: int | None
    temperature: float | None
    oscillation: bool | None
    heating: int | None
    timer: int | None = None
    remaining: int | None = None

    @classmethod
    def parse(cls, data):
        if not isinstance(data, dict):
            raise HeaterError("Could not read the heater state.")
        model, device_id = data.get("D01S05"), data.get("DeviceId")
        if (
            not isinstance(model, str)
            or model.split("/")[0] != "CX3120"
            or not isinstance(device_id, str)
            or not device_id.strip()
        ):
            raise HeaterError("Could not verify the CX3120 model and device ID.")
        power = integer(data.get("D03102"))
        if power not in (0, 1):
            raise HeaterError("The heater did not report its power state.")
        mode = integer(data.get("D0310C"))
        target = integer(data.get("D0310E"))
        temperature = integer(data.get("D03224"))
        oscillation = integer(data.get("D0320F"))
        timer = integer(data.get("D03110"))
        remaining = integer(data.get("D03211"))
        return cls(
            device_id,
            model,
            power == 1,
            mode if mode in MODES else None,
            target if target is not None and 1 <= target <= 37 else None,
            temperature / 10
            if temperature is not None and -500 <= temperature <= 1000
            else None,
            oscillation == 45 if oscillation in (0, 45) else None,
            integer(data.get("D0313F")),
            timer if timer is not None and 0 <= timer <= 13 else None,
            remaining if remaining is not None and 0 <= remaining <= 720 else None,
        )

    @property
    def activity(self):
        if not self.power:
            return "Off"
        return {
            65: "Heating",
            66: "Heating",
            67: "Heating",
            -16: "Target reached",
            0: "Fan",
        }.get(self.heating, "On")


def command_values(key, value):
    allowed = {
        "D03102": (0, 1),
        "D0310C": MODES,
        "D0310E": range(1, 38),
        "D0320F": (0, 45),
        "D03110": (0, *range(2, 14)),
    }
    if key not in allowed or type(value) is not int or value not in allowed[key]:
        raise HeaterError("Invalid heater command.")
    return {key: value}


class HeaterClient:
    def __init__(self, host, device_id=None, factory=None):
        self.host, self.device_id = host, device_id
        self.factory = factory

    async def _open(self):
        if self.factory is None:
            from aioairctrl import CoAPClient

            factory = CoAPClient.create
        else:
            factory = self.factory
        return await asyncio.wait_for(factory(host=self.host), TIMEOUT)

    async def _read(self, client):
        data, _ = await asyncio.wait_for(client.get_status(), TIMEOUT)
        state = Snapshot.parse(data)
        if self.device_id is not None and state.device_id != self.device_id:
            raise HeaterError("A different heater is at this address. Search again.")
        self.device_id = state.device_id
        return state

    async def read(self):
        client = await self._open()
        try:
            return await self._read(client)
        finally:
            await asyncio.wait_for(client.shutdown(), TIMEOUT)

    async def command(self, key, value):
        values = command_values(key, value)
        if self.device_id is None:
            raise HeaterError("Select and verify a heater first.")
        client = await self._open()
        timer_write_attempted = False
        try:
            before = await self._read(client)
            if key == "D0310E" and before.mode != 0:
                raise HeaterError("Target temperature is available only in Auto mode.")
            if key == "D03110" and (
                not before.power or before.timer is None or before.remaining is None
            ):
                raise HeaterError(
                    "Off timer requires the heater to be on with known timer readings."
                )
            if key == "D03110":
                if value == 0 and before.timer == 0 and before.remaining == 0:
                    return before
                if before.timer != 0 and before.remaining <= 1:
                    raise HeaterError(
                        "Timer is near expiry. Wait for a fresh device observation."
                    )
            # Never replay a timed-out command or add a power-on to another setting.
            timer_write_attempted = key == "D03110"
            accepted = await asyncio.wait_for(
                client.set_control_values(values, retry_count=0, resync=False), TIMEOUT
            )
            if accepted is not True:
                if key == "D03110":
                    # aioairctrl False only means vendor status was not success.
                    raise TimerUncertainError(
                        "the acknowledgement did not confirm success."
                    )
                raise HeaterError("The heater rejected the command.")
            field = {
                "D03102": "power",
                "D0310C": "mode",
                "D0310E": "target",
                "D0320F": "oscillation",
                "D03110": "timer",
            }[key]
            expected = bool(value) if key in ("D03102", "D0320F") else value
            for attempt in range(3):
                if attempt:
                    await asyncio.sleep(0.25)
                after = await self._read(client)
                if key == "D03110":
                    if not after.power:
                        raise TimerUncertainError(
                            "heater power changed. Refresh before trying again."
                        )
                    minutes = 0 if value == 0 else (value - 1) * 60
                    remaining_matches = (
                        after.remaining == 0
                        if value == 0
                        else after.remaining is not None
                        and minutes - 1 <= after.remaining <= minutes
                    )
                    if after.timer == value and remaining_matches:
                        return after
                elif getattr(after, field) == expected:
                    return after
            if key == "D03110":
                raise TimerUncertainError(
                    "the device did not confirm its setting and remaining time."
                )
            raise HeaterError(
                "Command sent, but the heater did not confirm the new state."
            )
        except TimerUncertainError:
            raise
        except (Exception, asyncio.CancelledError) as error:
            if timer_write_attempted:
                raise TimerUncertainError(
                    "confirmation was interrupted. Check the reported timer."
                ) from error
            raise
        finally:
            try:
                await asyncio.wait_for(client.shutdown(), TIMEOUT)
            except (Exception, asyncio.CancelledError) as error:
                if timer_write_attempted:
                    raise TimerUncertainError(
                        "the timer session could not finish. Check the reported timer."
                    ) from error
                raise

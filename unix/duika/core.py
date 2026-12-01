"""Validated device state and bounded encrypted CoAP operations."""

import asyncio
import re
from dataclasses import dataclass

MODES = {
    0: "Авто",
    66: "Низький · 900 Вт",
    67: "Середній · 1200 Вт",
    65: "Високий · 2000 Вт",
    -127: "Вентиляція",
}
TIMEOUT = 6


class HeaterError(Exception):
    """A safe, user-facing failure."""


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

    @classmethod
    def parse(cls, data):
        if not isinstance(data, dict):
            raise HeaterError("Не вдалося прочитати стан приладу.")
        model, device_id = data.get("D01S05"), data.get("DeviceId")
        if (
            not isinstance(model, str)
            or model.split("/")[0] != "CX3120"
            or not isinstance(device_id, str)
            or not device_id.strip()
        ):
            raise HeaterError("Не підтверджено модель CX3120 та ідентифікатор приладу.")
        power = integer(data.get("D03102"))
        if power not in (0, 1):
            raise HeaterError("Прилад не повідомив стан живлення.")
        mode = integer(data.get("D0310C"))
        target = integer(data.get("D0310E"))
        temperature = integer(data.get("D03224"))
        oscillation = integer(data.get("D0320F"))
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
        )

    @property
    def activity(self):
        if not self.power:
            return "Вимкнено"
        return {
            65: "Нагріває",
            66: "Нагріває",
            67: "Нагріває",
            -16: "Температуру досягнуто",
            0: "Вентиляція",
        }.get(self.heating, "Увімкнено")


def command_values(key, value):
    allowed = {
        "D03102": (0, 1),
        "D0310C": MODES,
        "D0310E": range(1, 38),
        "D0320F": (0, 45),
    }
    if key not in allowed or type(value) is not int or value not in allowed[key]:
        raise HeaterError("Неприпустима команда приладу.")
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
            raise HeaterError("За цією адресою інший прилад. Потрібен повторний пошук.")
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
            raise HeaterError("Спочатку виберіть та підтвердіть прилад.")
        client = await self._open()
        try:
            before = await self._read(client)
            if key == "D0310E" and before.mode != 0:
                raise HeaterError("Задана температура працює лише в режимі Авто.")
            # Never replay a timed-out command or add a power-on to another setting.
            accepted = await asyncio.wait_for(
                client.set_control_values(values, retry_count=0, resync=False), TIMEOUT
            )
            if accepted is not True:
                raise HeaterError("Прилад відхилив команду.")
            field = {
                "D03102": "power",
                "D0310C": "mode",
                "D0310E": "target",
                "D0320F": "oscillation",
            }[key]
            expected = bool(value) if key in ("D03102", "D0320F") else value
            for attempt in range(3):
                if attempt:
                    await asyncio.sleep(0.25)
                after = await self._read(client)
                if getattr(after, field) == expected:
                    return after
            raise HeaterError("Команду надіслано, але прилад не підтвердив новий стан.")
        finally:
            await asyncio.wait_for(client.shutdown(), TIMEOUT)

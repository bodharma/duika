import stat
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, Mock

from test_core import report

from duika.controller import Controller, load_device, save_device
from duika.core import HeaterError, Snapshot


class SettingsTests(unittest.TestCase):
    def test_private_atomic_settings_roundtrip(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "duika" / "device.json"
            self.assertEqual(load_device(path), (None, None))
            save_device(path, "synthetic-heater", "192.0.2.10")
            self.assertEqual(load_device(path), ("synthetic-heater", "192.0.2.10"))
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
            self.assertEqual(list(path.parent.iterdir()), [path])

    def test_corrupt_settings_fail_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "device.json"
            for text in (
                "{bad",
                "[]",
                '{"device_id":""}',
                '{"device_id":"synthetic-heater","host":"bad-host"}',
            ):
                path.write_text(text)
                with self.subTest(text=text), self.assertRaises(HeaterError):
                    load_device(path)


class ControllerTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name) / "device.json"
        self.state = Snapshot.parse(report())
        self.other = Snapshot.parse(report(DeviceId="different-synthetic-heater"))

    async def test_first_start_discovers_without_an_ip(self):
        finder = AsyncMock(return_value=[("192.0.2.10", self.state)])
        controller = Controller(self.path, finder=finder)
        await controller.refresh()
        self.assertEqual(controller.device_id, self.state.device_id)
        self.assertEqual(load_device(self.path), (self.state.device_id, "192.0.2.10"))

    async def test_multiple_devices_require_explicit_choice(self):
        finder = AsyncMock(
            return_value=[("192.0.2.10", self.state), ("192.0.2.11", self.other)]
        )
        client = Mock()
        client.return_value.read = AsyncMock(return_value=self.other)
        controller = Controller(self.path, finder=finder, client=client)
        with self.assertRaises(HeaterError):
            await controller.refresh()
        self.assertIsNone(controller.state)
        self.assertFalse(self.path.exists())
        await controller.select(self.other.device_id)
        client.assert_called_with("192.0.2.11", self.other.device_id)
        self.assertEqual(controller.state, self.other)

    async def test_reassigned_ip_recovers_same_identity(self):
        save_device(self.path, self.state.device_id, "192.0.2.10")
        finder = AsyncMock(
            return_value=[("192.0.2.11", self.state), ("192.0.2.10", self.other)]
        )
        client = Mock()
        client.return_value.read = AsyncMock(side_effect=HeaterError("wrong identity"))
        controller = Controller(self.path, finder=finder, client=client)
        await controller.refresh()
        self.assertEqual(controller.host, "192.0.2.11")
        self.assertEqual(controller.device_id, self.state.device_id)
        self.assertFalse(client.return_value.command.called)

    async def test_saved_identity_never_switches_to_another_heater(self):
        save_device(self.path, self.state.device_id, "192.0.2.10")
        finder = AsyncMock(return_value=[("192.0.2.10", self.other)])
        client = Mock()
        client.return_value.read = AsyncMock(side_effect=TimeoutError)
        controller = Controller(self.path, finder=finder, client=client)
        with self.assertRaises(HeaterError):
            await controller.refresh()
        self.assertIsNone(controller.state)
        self.assertEqual(controller.device_id, self.state.device_id)
        self.assertEqual(load_device(self.path)[0], self.state.device_id)
        with self.assertRaises(HeaterError):
            await controller.command("D03102", 1)
        self.assertFalse(client.return_value.command.called)

    async def test_failed_command_clears_stale_state_and_is_not_replayed(self):
        save_device(self.path, self.state.device_id, "192.0.2.10")
        client = Mock()
        client.return_value.command = AsyncMock(side_effect=TimeoutError)
        controller = Controller(self.path, client=client)
        controller.state = self.state
        with self.assertRaises(TimeoutError):
            await controller.command("D03102", 1)
        self.assertIsNone(controller.state)
        client.return_value.command.assert_awaited_once_with("D03102", 1)

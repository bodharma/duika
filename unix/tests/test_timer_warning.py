import json
import stat
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

from test_core import report

from duika.controller import Controller, save_device
from duika.core import HeaterError, Snapshot, TimerUncertainError


class TimerWarningTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.path = Path(self.temporary.name) / "device.json"
        self.warning_path = self.path.with_name("timer-warning.json")
        self.state = Snapshot.parse(report(D03102=1, D03110=2, D03211=60))
        save_device(self.path, self.state.device_id, "192.0.2.10")
        self.client = Mock()
        self.client.return_value.read = AsyncMock(return_value=self.state)
        self.client.return_value.command = AsyncMock(
            side_effect=TimerUncertainError("synthetic timeout")
        )
        self.controller = Controller(self.path, client=self.client)
        self.controller.state = self.state

    async def mark_uncertain(self):
        with self.assertRaises(TimerUncertainError):
            await self.controller.command("D03110", 2)
        self.assertTrue(self.controller.timer_uncertain)

    async def test_warning_is_private_device_flags_and_survives_read_and_restart(self):
        await self.mark_uncertain()
        self.assertEqual(
            json.loads(self.warning_path.read_text()), {self.state.device_id: True}
        )
        self.assertEqual(stat.S_IMODE(self.warning_path.stat().st_mode), 0o600)
        await self.controller.refresh()
        self.assertTrue(self.controller.timer_uncertain)
        restarted = Controller(self.path, client=self.client)
        self.assertTrue(restarted.timer_uncertain)
        await restarted.refresh()
        self.assertTrue(restarted.timer_uncertain)
        self.client.return_value.command.assert_awaited_once_with("D03110", 2)

    async def test_warning_survives_identity_preserving_reconnection(self):
        await self.mark_uncertain()
        self.client.return_value.read.side_effect = TimeoutError
        self.controller.finder = AsyncMock(return_value=[("192.0.2.11", self.state)])
        await self.controller.refresh()
        self.assertEqual(self.controller.host, "192.0.2.11")
        self.assertTrue(self.controller.timer_uncertain)
        self.assertTrue(Controller(self.path, client=self.client).timer_uncertain)
        self.client.return_value.command.assert_awaited_once_with("D03110", 2)

    async def test_observed_clear_clears_warning_and_restart_state(self):
        await self.mark_uncertain()
        self.client.return_value.read.return_value = Snapshot.parse(
            report(D03102=0, D03110=0, D03211=0)
        )
        await self.controller.refresh()
        self.assertFalse(self.controller.timer_uncertain)
        self.assertEqual(
            json.loads(self.warning_path.read_text()), {self.state.device_id: False}
        )
        self.assertFalse(Controller(self.path, client=self.client).timer_uncertain)

    async def test_confirmed_explicit_timer_action_clears_warning(self):
        await self.mark_uncertain()
        await self.controller.refresh()
        self.client.return_value.command.side_effect = None
        self.client.return_value.command.return_value = self.state
        await self.controller.command("D03110", 2)
        self.assertFalse(self.controller.timer_uncertain)
        self.assertFalse(Controller(self.path, client=self.client).timer_uncertain)

    async def test_other_actions_and_ordinary_failures_do_not_clear_or_create_warning(
        self,
    ):
        self.client.return_value.command.side_effect = HeaterError(
            "synthetic preflight guard"
        )
        with self.assertRaises(HeaterError):
            await self.controller.command("D03110", 2)
        self.assertFalse(self.controller.timer_uncertain)
        self.assertFalse(self.warning_path.exists())
        self.controller.state = self.state
        self.client.return_value.command.side_effect = TimerUncertainError(
            "synthetic timeout"
        )
        await self.mark_uncertain()
        await self.controller.refresh()
        self.client.return_value.command.side_effect = None
        self.client.return_value.command.return_value = self.state
        await self.controller.command("D0310C", 0)
        self.assertTrue(self.controller.timer_uncertain)

    async def test_warning_save_failure_keeps_in_memory_warning_and_controls(self):
        with patch(
            "duika.controller.save_json",
            side_effect=OSError("synthetic read-only preferences"),
        ):
            await self.mark_uncertain()
        self.assertTrue(self.controller.timer_warning_save_failed)
        await self.controller.refresh()
        self.assertIsNotNone(self.controller.state)
        self.assertTrue(self.controller.timer_uncertain)
        self.assertFalse(self.controller.timer_warning_save_failed)
        self.assertEqual(
            json.loads(self.warning_path.read_text()), {self.state.device_id: True}
        )

    async def test_invalid_warning_preference_is_conservatively_sticky(self):
        self.warning_path.write_text("not valid JSON")
        restarted = Controller(self.path, client=self.client)
        self.assertTrue(restarted.timer_uncertain)
        await restarted.refresh()
        self.assertTrue(restarted.timer_uncertain)

    async def select_state(self, controller, state):
        self.client.return_value.read.return_value = state
        await controller.select(state.device_id)

    async def test_heater_b_clear_cannot_erase_heater_a_warning_or_restart_state(self):
        other = Snapshot.parse(
            report(DeviceId="other-synthetic-heater", D03102=1, D03110=0, D03211=0)
        )
        devices = [("192.0.2.10", self.state), ("192.0.2.11", other)]
        self.controller.devices = devices
        await self.mark_uncertain()
        await self.select_state(self.controller, other)
        self.assertFalse(self.controller.timer_uncertain)
        await self.select_state(self.controller, self.state)
        self.assertTrue(self.controller.timer_uncertain)
        restarted = Controller(self.path, client=self.client)
        self.assertTrue(restarted.timer_uncertain)
        restarted.devices = devices
        await self.select_state(restarted, other)
        self.assertFalse(restarted.timer_uncertain)
        await self.select_state(restarted, self.state)
        self.assertTrue(restarted.timer_uncertain)

    async def test_two_pending_origins_survive_and_clear_independently(self):
        other = Snapshot.parse(
            report(DeviceId="other-synthetic-heater", D03102=1, D03110=3, D03211=120)
        )
        devices = [("192.0.2.10", self.state), ("192.0.2.11", other)]
        self.controller.devices = devices
        await self.mark_uncertain()
        await self.select_state(self.controller, other)
        await self.mark_uncertain()
        self.assertEqual(
            json.loads(self.warning_path.read_text()),
            {self.state.device_id: True, other.device_id: True},
        )
        restarted = Controller(self.path, client=self.client)
        self.assertTrue(restarted.timer_uncertain)
        restarted.devices = devices
        await self.select_state(restarted, self.state)
        self.client.return_value.read.return_value = Snapshot.parse(
            report(D03102=1, D03110=0, D03211=0)
        )
        await restarted.refresh()
        self.assertFalse(restarted.timer_uncertain)
        await self.select_state(restarted, other)
        self.assertTrue(restarted.timer_uncertain)
        restarted_again = Controller(self.path, client=self.client)
        self.assertTrue(restarted_again.timer_uncertain)
        self.client.return_value.read.return_value = other
        await restarted_again.refresh()
        self.client.return_value.command.side_effect = None
        self.client.return_value.command.return_value = other
        await restarted_again.command("D03110", 3)
        self.assertFalse(restarted_again.timer_uncertain)
        self.assertEqual(
            json.loads(self.warning_path.read_text()),
            {self.state.device_id: False, other.device_id: False},
        )

    async def test_legacy_boolean_is_bound_to_saved_device_before_switching(self):
        self.warning_path.write_text("true")
        restarted = Controller(self.path, client=self.client)
        self.assertTrue(restarted.timer_uncertain)
        self.assertEqual(
            json.loads(self.warning_path.read_text()), {self.state.device_id: True}
        )

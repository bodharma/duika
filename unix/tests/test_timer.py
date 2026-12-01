import asyncio
import unittest
from unittest.mock import patch

from test_core import FakeCoAP, report

from duika.core import (
    HeaterClient,
    HeaterError,
    Snapshot,
    TimerUncertainError,
    command_values,
)


def timer_report(**changes):
    return report(D03102=1, D03110=0, D03211=0, **changes)


class TimerStateTests(unittest.TestCase):
    def test_optional_timer_fields_and_existing_half_hour(self):
        self.assertIsNone(Snapshot.parse(report()).timer)
        self.assertIsNone(Snapshot.parse(report()).remaining)
        for code in range(14):
            state = Snapshot.parse(report(D03110=code, D03211=720))
            self.assertEqual(state.timer, code)
            self.assertEqual(state.remaining, 720)
        for code, remaining in ((14, 721), (-1, -1), (True, True), (0.5, 1.5)):
            state = Snapshot.parse(report(D03110=code, D03211=remaining))
            self.assertIsNone(state.timer)
            self.assertIsNone(state.remaining)

    def test_write_codes_are_cancel_and_one_to_twelve_hours_only(self):
        for code in (0, *range(2, 14)):
            self.assertEqual(command_values("D03110", code), {"D03110": code})
        for code in (1, -1, 14, True, "2"):
            with self.subTest(code=code), self.assertRaises(HeaterError):
                command_values("D03110", code)


class TimerClientTests(unittest.IsolatedAsyncioTestCase):
    def client(self, fake):
        async def factory(host):
            self.assertEqual(host, "192.0.2.10")
            return fake

        return HeaterClient("192.0.2.10", "synthetic-heater", factory)

    async def test_fresh_off_or_unknown_state_blocks_setting_and_cancel(self):
        for changes in ({"D03102": 0}, {"D03110": None}, {"D03211": None}):
            for code in (0, 2):
                fake = FakeCoAP([report(D03102=1, D03110=0, D03211=0) | changes])
                with (
                    self.subTest(changes=changes, code=code),
                    self.assertRaises(HeaterError),
                ):
                    await self.client(fake).command("D03110", code)
                self.assertFalse(fake.sent)
                self.assertTrue(fake.closed)

    async def test_identity_or_model_change_blocks_timer(self):
        for changes in ({"DeviceId": "other-synthetic-heater"}, {"D01S05": "OTHER/00"}):
            fake = FakeCoAP([timer_report() | changes])
            with self.assertRaises(HeaterError):
                await self.client(fake).command("D03110", 2)
            self.assertFalse(fake.sent)

    async def test_set_and_cancel_are_single_field_confirmed_writes(self):
        for code in (0, 2, 13):
            before = timer_report() | ({"D03110": 2, "D03211": 60} if code == 0 else {})
            after = timer_report() | {
                "D03110": code,
                "D03211": 0 if code == 0 else (code - 1) * 60,
            }
            fake = FakeCoAP([before, after])
            state = await self.client(fake).command("D03110", code)
            self.assertEqual(state.timer, code)
            self.assertTrue(state.power)
            self.assertEqual(
                fake.sent, [({"D03110": code}, {"retry_count": 0, "resync": False})]
            )

    async def test_ack_without_timer_or_power_confirmation_fails(self):
        for after in (timer_report(), timer_report() | {"D03110": 2, "D03102": 0}):
            fake = FakeCoAP([timer_report(), after, after, after])
            with self.assertRaises(HeaterError):
                await self.client(fake).command("D03110", 2)
            self.assertEqual(len(fake.sent), 1)

    async def test_cancel_already_clear_is_a_read_only_noop(self):
        fake = FakeCoAP([timer_report()])
        state = await self.client(fake).command("D03110", 0)
        self.assertEqual((state.timer, state.remaining), (0, 0))
        self.assertFalse(fake.sent)
        self.assertTrue(fake.closed)

    async def test_running_timer_near_expiry_cannot_be_changed(self):
        for remaining in (0, 1):
            for code in (0, 2):
                fake = FakeCoAP([timer_report() | {"D03110": 2, "D03211": remaining}])
                with self.assertRaises(HeaterError):
                    await self.client(fake).command("D03110", code)
                self.assertFalse(fake.sent)

    async def test_set_requires_plausible_remaining_minutes_and_cancel_requires_zero(
        self,
    ):
        for remaining in (59, 60):
            fake = FakeCoAP(
                [timer_report(), timer_report() | {"D03110": 2, "D03211": remaining}]
            )
            self.assertEqual(
                (await self.client(fake).command("D03110", 2)).remaining, remaining
            )
        for code, remaining in ((2, 0), (2, 58), (2, 61), (0, 1)):
            before = timer_report() | ({"D03110": 2, "D03211": 60} if code == 0 else {})
            after = timer_report() | {"D03110": code, "D03211": remaining}
            fake = FakeCoAP([before, after, after, after])
            with self.assertRaises(HeaterError):
                await self.client(fake).command("D03110", code)
            self.assertEqual(len(fake.sent), 1)

    async def test_unexpected_power_change_is_uncertain_without_cleanup(self):
        fake = FakeCoAP(
            [timer_report(), timer_report() | {"D03110": 2, "D03211": 60, "D03102": 0}]
        )
        with self.assertRaisesRegex(TimerUncertainError, "uncertain"):
            await self.client(fake).command("D03110", 2)
        self.assertEqual(
            fake.sent, [({"D03110": 2}, {"retry_count": 0, "resync": False})]
        )

    async def test_timeout_is_not_replayed(self):
        class SlowTimer(FakeCoAP):
            async def set_control_values(self, values, **options):
                self.sent.append(values)
                await asyncio.sleep(10)

        fake = SlowTimer([timer_report()])
        with patch("duika.core.TIMEOUT", 0.01), self.assertRaises(TimerUncertainError):
            await self.client(fake).command("D03110", 2)
        self.assertEqual(fake.sent, [{"D03110": 2}])
        self.assertTrue(fake.closed)

    async def test_unknown_ack_and_post_write_decode_error_are_uncertain(self):
        for accepted in (False, None):
            fake = FakeCoAP([timer_report()], accepted=accepted)
            with self.assertRaises(TimerUncertainError):
                await self.client(fake).command("D03110", 2)
            self.assertEqual(len(fake.sent), 1)
        fake = FakeCoAP([timer_report(), {"malformed": True}])
        with self.assertRaises(TimerUncertainError):
            await self.client(fake).command("D03110", 2)
        self.assertEqual(len(fake.sent), 1)

    async def test_pre_write_guard_is_not_timer_uncertainty(self):
        fake = FakeCoAP([timer_report() | {"D03102": 0}])
        with self.assertRaises(HeaterError) as caught:
            await self.client(fake).command("D03110", 2)
        self.assertNotIsInstance(caught.exception, TimerUncertainError)
        self.assertFalse(fake.sent)

    async def test_cancellation_after_write_attempt_remains_uncertain(self):
        started = asyncio.Event()

        class PendingTimer(FakeCoAP):
            async def set_control_values(self, values, **options):
                self.sent.append(values)
                started.set()
                await asyncio.Event().wait()

        fake = PendingTimer([timer_report()])
        task = asyncio.create_task(self.client(fake).command("D03110", 2))
        await started.wait()
        task.cancel()
        with self.assertRaises(TimerUncertainError):
            await task
        self.assertEqual(fake.sent, [{"D03110": 2}])
        self.assertTrue(fake.closed)

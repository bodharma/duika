import asyncio
import unittest
from unittest.mock import patch

from duika.core import MODES, HeaterClient, HeaterError, Snapshot, command_values


def report(**overrides):
    return {
        "D01S05": "CX3120/00",
        "DeviceId": "synthetic-heater",
        "D03102": 0,
        "D0310C": 0,
        "D0310E": 20,
        "D03224": 215,
        "D0320F": 0,
        **overrides,
    }


class FakeCoAP:
    def __init__(self, states, accepted=True):
        self.states = iter(states)
        self.accepted = accepted
        self.sent = []
        self.closed = False

    async def get_status(self):
        return next(self.states), 60

    async def set_control_values(self, values, **options):
        self.sent.append((values, options))
        return self.accepted

    async def shutdown(self):
        self.closed = True


class StateTests(unittest.TestCase):
    def test_temperature_and_supported_controls(self):
        state = Snapshot.parse(report(D03224="-15", D03102="1", D0320F=45))
        self.assertEqual(state.temperature, -1.5)
        self.assertTrue(state.power)
        self.assertTrue(state.oscillation)
        for mode in MODES:
            self.assertEqual(Snapshot.parse(report(D0310C=mode)).mode, mode)

    def test_wrong_or_missing_identity_is_rejected(self):
        for changes in (
            {"D01S05": "CX3120-other"},
            {"D01S05": "AC3120/00"},
            {"DeviceId": ""},
            {"DeviceId": " "},
            {"DeviceId": None},
        ):
            with self.subTest(changes=changes), self.assertRaises(HeaterError):
                Snapshot.parse(report(**changes))

    def test_power_requires_integer_zero_or_one(self):
        for value in (None, True, False, 2, "on", 0.5):
            with self.subTest(value=value), self.assertRaises(HeaterError):
                Snapshot.parse(report(D03102=value))

    def test_unknown_optional_state_is_not_invented(self):
        state = Snapshot.parse(report(D0310C=22, D0310E=38, D03224=65535, D0320F=90))
        self.assertIsNone(state.mode)
        self.assertIsNone(state.target)
        self.assertIsNone(state.temperature)
        self.assertIsNone(state.oscillation)

    def test_commands_validate_boundaries_and_do_not_add_power(self):
        for key, value in (
            ("D0310E", 1),
            ("D0310E", 37),
            ("D0310C", -127),
            ("D0320F", 45),
        ):
            self.assertEqual(command_values(key, value), {key: value})
        for key, value in (
            ("unknown", 1),
            ("D0310E", 0),
            ("D0310E", 38),
            ("D0310E", 21.5),
            ("D03102", True),
            ("D0320F", 1),
            ("D0310C", 1),
        ):
            with self.subTest(key=key, value=value), self.assertRaises(HeaterError):
                command_values(key, value)


class ClientTests(unittest.IsolatedAsyncioTestCase):
    def client(self, fake, identity="synthetic-heater"):
        async def factory(host):
            self.assertEqual(host, "192.0.2.10")
            return fake

        return HeaterClient("192.0.2.10", identity, factory)

    async def test_read_always_closes_connection(self):
        fake = FakeCoAP([report()])
        self.assertEqual((await self.client(fake).read()).temperature, 21.5)
        self.assertTrue(fake.closed)
        self.assertFalse(fake.sent)

    async def test_identity_mismatch_blocks_controls(self):
        fake = FakeCoAP([report(DeviceId="different-synthetic-heater")])
        with self.assertRaises(HeaterError):
            await self.client(fake).command("D03102", 1)
        self.assertFalse(fake.sent)
        self.assertTrue(fake.closed)

    async def test_unselected_identity_cannot_send(self):
        fake = FakeCoAP([])
        with self.assertRaises(HeaterError):
            await self.client(fake, None).command("D03102", 1)
        self.assertFalse(fake.sent)

    async def test_wrong_model_cannot_send(self):
        fake = FakeCoAP([report(D01S05="AC3120/00")])
        with self.assertRaises(HeaterError):
            await self.client(fake).command("D03102", 1)
        self.assertFalse(fake.sent)

    async def test_target_requires_auto_from_fresh_read(self):
        fake = FakeCoAP([report(D0310C=65)])
        with self.assertRaises(HeaterError):
            await self.client(fake).command("D0310E", 23)
        self.assertFalse(fake.sent)

    async def test_single_field_command_has_confirmed_readback(self):
        fake = FakeCoAP([report(), report(D0310C=66)])
        state = await self.client(fake).command("D0310C", 66)
        self.assertEqual(state.mode, 66)
        self.assertFalse(state.power)
        self.assertEqual(
            fake.sent, [({"D0310C": 66}, {"retry_count": 0, "resync": False})]
        )
        self.assertTrue(fake.closed)

    async def test_all_control_fields_read_back(self):
        for key, value in (("D03102", 1), ("D0310E", 37), ("D0320F", 45)):
            fake = FakeCoAP([report(), report(**{key: value})])
            await self.client(fake).command(key, value)
            self.assertEqual(len(fake.sent), 1)

    async def test_success_ack_without_readback_is_failure(self):
        fake = FakeCoAP([report()] * 4)
        with self.assertRaises(HeaterError):
            await self.client(fake).command("D03102", 1)
        self.assertEqual(len(fake.sent), 1)
        self.assertTrue(fake.closed)

    async def test_readback_identity_change_is_failure(self):
        fake = FakeCoAP(
            [report(), report(DeviceId="different-synthetic-heater", D03102=1)]
        )
        with self.assertRaises(HeaterError):
            await self.client(fake).command("D03102", 1)
        self.assertTrue(fake.closed)

    async def test_rejected_command_is_not_retried(self):
        fake = FakeCoAP([report()], accepted=False)
        with self.assertRaises(HeaterError):
            await self.client(fake).command("D03102", 1)
        self.assertEqual(len(fake.sent), 1)

    async def test_timeout_is_bounded_and_does_not_replay(self):
        class SlowCoAP(FakeCoAP):
            async def set_control_values(self, values, **options):
                self.sent.append(values)
                await asyncio.sleep(10)

        fake = SlowCoAP([report()])
        with patch("duika.core.TIMEOUT", 0.01), self.assertRaises(TimeoutError):
            await self.client(fake).command("D03102", 1)
        self.assertEqual(len(fake.sent), 1)
        self.assertTrue(fake.closed)

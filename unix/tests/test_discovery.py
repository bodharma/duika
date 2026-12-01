import json
import unittest
from unittest.mock import Mock, patch

from aiocoap import ACK, CONTENT, Message

from duika.discovery import (
    bsd_interfaces,
    linux_interfaces,
    local_hosts,
    probe,
    sync_packet,
    valid_response,
)

LINUX = json.dumps(
    [
        {
            "flags": ["UP", "LOOPBACK"],
            "addr_info": [{"family": "inet", "local": "127.0.0.1", "prefixlen": 8}],
        },
        {
            "flags": ["UP", "BROADCAST"],
            "addr_info": [
                {"family": "inet", "local": "192.0.2.2", "prefixlen": 24},
                {"family": "inet6", "local": "::1", "prefixlen": 128},
            ],
        },
        {
            "flags": ["BROADCAST"],
            "addr_info": [{"family": "inet", "local": "198.51.100.2", "prefixlen": 24}],
        },
    ]
)
BSD = """lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> metric 0 mtu 16384
\tinet 127.0.0.1 netmask 0xff000000
em0: flags=8863<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500
\tinet 192.0.2.2 netmask 0xffffff00 broadcast 192.0.2.255
\tinet6 fe80::1%em0 prefixlen 64 scopeid 0x1
em1: flags=8802<BROADCAST,SIMPLEX,MULTICAST> metric 0 mtu 1500
\tinet 198.51.100.2 netmask 0xffffff00 broadcast 198.51.100.255
"""


class InterfaceTests(unittest.TestCase):
    def test_linux_filters_loopback_ipv6_and_down(self):
        self.assertEqual([str(ip) for ip in linux_interfaces(LINUX)], ["192.0.2.2/24"])

    def test_freebsd_hex_and_decimal_netmasks(self):
        for output in (BSD, BSD.replace("0xffffff00", "255.255.255.0")):
            self.assertEqual(
                [str(ip) for ip in bsd_interfaces(output)], ["192.0.2.2/24"]
            )

    def test_hosts_exclude_own_network_and_broadcast(self):
        with (
            patch("duika.discovery.platform.system", return_value="Linux"),
            patch("duika.discovery.subprocess.run", return_value=Mock(stdout=LINUX)),
        ):
            hosts = local_hosts()
        self.assertEqual(len(hosts), 253)
        self.assertNotIn("192.0.2.2", hosts)
        self.assertNotIn("192.0.2.0", hosts)
        self.assertNotIn("192.0.2.255", hosts)
        self.assertIn("192.0.2.10", hosts)

    def test_freebsd_enumeration_uses_ifconfig(self):
        with (
            patch("duika.discovery.platform.system", return_value="FreeBSD"),
            patch(
                "duika.discovery.subprocess.run", return_value=Mock(stdout=BSD)
            ) as run,
        ):
            self.assertIn("192.0.2.10", local_hosts())
            self.assertEqual(run.call_args.args[0], ["/sbin/ifconfig", "-a"])

    def test_large_subnet_remains_bounded(self):
        output = LINUX.replace('"prefixlen": 24', '"prefixlen": 16')
        with (
            patch("duika.discovery.platform.system", return_value="Linux"),
            patch("duika.discovery.subprocess.run", return_value=Mock(stdout=output)),
        ):
            self.assertEqual(len(local_hosts()), 253)


class PacketTests(unittest.TestCase):
    def response(self, token=b"test", payload=b"1234ABCD"):
        return Message(
            mtype=ACK, code=CONTENT, mid=1, token=token, payload=payload
        ).encode()

    def test_sync_request_path_token_and_nonce(self):
        message = Message.decode(sync_packet(b"test"))
        self.assertEqual(message.opt.uri_path, ("sys", "dev", "sync"))
        self.assertEqual(message.token, b"test")
        self.assertEqual(len(message.payload), 8)
        self.assertEqual(str(message.code), "POST")

    def test_only_matched_valid_sync_responses_are_accepted(self):
        self.assertTrue(valid_response(self.response(), 5683, b"test"))
        self.assertFalse(valid_response(self.response(), 5000, b"test"))
        self.assertFalse(valid_response(self.response(), 5683, b"nope"))
        self.assertFalse(
            valid_response(self.response(payload=b"invalid"), 5683, b"test")
        )
        self.assertFalse(valid_response(b"truncated", 5683, b"test"))

    def test_discovery_retries_without_sending_control(self):
        import socket

        fake = Mock()
        fake.__enter__ = Mock(return_value=fake)
        fake.__exit__ = Mock(return_value=False)
        fake.recvfrom.side_effect = socket.timeout
        with patch("duika.discovery.socket.socket", return_value=fake):
            self.assertEqual(probe(["192.0.2.10"]), [])
        self.assertEqual(fake.sendto.call_count, 2)
        for call in fake.sendto.call_args_list:
            self.assertEqual(Message.decode(call.args[0]).opt.uri_path[-1], "sync")

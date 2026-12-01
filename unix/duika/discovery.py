"""IPv4 LAN discovery without root, Nmap, cloud calls or device control."""

import asyncio
import ipaddress
import json
import platform
import re
import secrets
import socket
import subprocess
import time

from .core import HeaterClient, HeaterError


def linux_interfaces(output):
    interfaces = []
    for interface in json.loads(output):
        flags = interface.get("flags", [])
        if "UP" not in flags or "BROADCAST" not in flags or "LOOPBACK" in flags:
            continue
        for address in interface.get("addr_info", []):
            if address.get("family") == "inet":
                interfaces.append(
                    ipaddress.IPv4Interface(
                        f"{address['local']}/{address['prefixlen']}"
                    )
                )
    return interfaces


def bsd_interfaces(output):
    interfaces, active = [], False
    for line in output.splitlines():
        if line and not line[0].isspace():
            match = re.search(r"flags=\d+<([^>]+)>", line)
            flags = match.group(1).split(",") if match else []
            active = "UP" in flags and "BROADCAST" in flags and "LOOPBACK" not in flags
        elif active:
            match = re.search(
                r"\binet (\d+\.\d+\.\d+\.\d+) netmask (0x[\da-fA-F]+|[\d.]+)", line
            )
            if match:
                mask = match.group(2)
                if mask.startswith("0x"):
                    mask = str(ipaddress.IPv4Address(int(mask, 16)))
                interfaces.append(ipaddress.IPv4Interface(f"{match.group(1)}/{mask}"))
    return interfaces


def local_hosts():
    if platform.system() == "Linux":
        result = subprocess.run(
            ["ip", "-j", "-4", "address", "show"],
            check=True,
            capture_output=True,
            text=True,
            timeout=5,
        )
        interfaces = linux_interfaces(result.stdout)
    elif platform.system() == "FreeBSD":
        result = subprocess.run(
            ["/sbin/ifconfig", "-a"],
            check=True,
            capture_output=True,
            text=True,
            timeout=5,
        )
        interfaces = bsd_interfaces(result.stdout)
    else:
        raise HeaterError("This version supports Linux and FreeBSD.")
    hosts = set()
    for interface in interfaces:
        # shortcut: probe at most one /24 per interface; add routed discovery when needed.
        network = (
            interface.network
            if interface.network.prefixlen >= 24
            else ipaddress.IPv4Network(f"{interface.ip}/24", strict=False)
        )
        if network.prefixlen <= 30:
            hosts.update(str(host) for host in network.hosts() if host != interface.ip)
    if not hosts:
        raise HeaterError("No active local IPv4 network found for discovery.")
    return sorted(hosts)


def sync_packet(token):
    from aiocoap import NON, POST, Message

    message = Message(
        mtype=NON,
        code=POST,
        mid=secrets.randbelow(65536),
        token=token,
        payload=secrets.token_hex(4).upper().encode("ascii"),
    )
    message.opt.uri_path = ("sys", "dev", "sync")
    return message.encode()


def valid_response(data, port, token):
    from aiocoap import Message

    try:
        response = Message.decode(data)
        return (
            port == 5683
            and response.token == token
            and response.code.is_successful()
            and re.fullmatch(rb"[0-9a-fA-F]{8}", response.payload) is not None
        )
    except Exception:
        return False


def probe(hosts):
    token = secrets.token_bytes(4)
    request = sync_packet(token)
    responders = set()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024 * 1024)
        for _ in range(2):
            for host in hosts:
                try:
                    sock.sendto(request, (host, 5683))
                except OSError:
                    continue
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                sock.settimeout(max(0.01, deadline - time.monotonic()))
                try:
                    data, (host, port) = sock.recvfrom(65535)
                except TimeoutError:
                    break
                if host in hosts and valid_response(data, port, token):
                    responders.add(host)
    return sorted(responders)


async def discover():
    hosts = await asyncio.to_thread(local_hosts)
    responders = await asyncio.to_thread(probe, hosts)
    semaphore = asyncio.Semaphore(8)

    async def verify(host):
        async with semaphore:
            try:
                return host, await HeaterClient(host).read()
            except Exception:
                return None

    return [
        device
        for device in await asyncio.gather(*(verify(host) for host in responders))
        if device
    ]

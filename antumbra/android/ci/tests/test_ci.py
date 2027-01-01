# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit tests for the Antumbra CI tools: the pcap reader, the leak
analyser, citool, summary and the emulator job's module_parsers levels.
Every capture is generated here, frame by frame, so the tests need nothing
but the standard library (and bash).

Run: python3 -B -m unittest discover -s antumbra/android/ci/tests -v
"""

import contextlib
import io
import ipaddress
import json
import hashlib
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
import xml.etree.ElementTree as ET

sys.dont_write_bytecode = True
CI = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, CI)

import citool  # noqa: E402
import leak_analyser as la  # noqa: E402
import pcapread  # noqa: E402
import summary  # noqa: E402

GUEST_MAC = "02:15:b2:00:00:00"
SLIRP_GW_MAC = "52:55:0a:00:02:02"
SLIRP_DNS_MAC = "52:55:0a:00:02:03"
GUEST = "10.0.2.15"


# --- Frame builders ---------------------------------------------------------

def mac(s):
    return bytes(int(x, 16) for x in s.split(":"))


def eth(src, dst, etype, payload):
    return mac(dst) + mac(src) + struct.pack(">H", etype) + payload


def ipv4(src, dst, proto, l4, frag=0):
    hdr = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(l4), 1, frag, 64, proto, 0,
                      ipaddress.IPv4Address(src).packed, ipaddress.IPv4Address(dst).packed)
    return hdr + l4


def ipv6(src, dst, nh, l4):
    return struct.pack(">IHBB16s16s", 0x60000000, len(l4), nh, 255,
                       ipaddress.IPv6Address(src).packed, ipaddress.IPv6Address(dst).packed) + l4


def tcp(sport, dport, flags=0x02, payload=b""):
    return struct.pack(">HHIIBBHHH", sport, dport, 1, 0, 5 << 4, flags, 65535, 0, 0) + payload


def udp(sport, dport, payload=b""):
    return struct.pack(">HHHH", sport, dport, 8 + len(payload), 0) + payload


def arp(op, sha, spa, tha, tpa):
    return struct.pack(">HHBBH6s4s6s4s", 1, 0x0800, 6, 4, op, mac(sha), ipaddress.IPv4Address(spa).packed,
                       mac(tha), ipaddress.IPv4Address(tpa).packed)


def dns_query(name, qid=0x1234):
    q = b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\x00"
    return struct.pack(">HHHHHH", qid, 0x0100, 1, 0, 0, 0) + q + struct.pack(">HH", 1, 1)


def client_hello(sni):
    name = sni.encode()
    sn = struct.pack(">BH", 0, len(name)) + name
    ext = struct.pack(">HH", 0, len(sn) + 2) + struct.pack(">H", len(sn)) + sn
    body = b"\x03\x03" + b"\x11" * 32 + b"\x00" + b"\x00\x02\x13\x01" + b"\x01\x00" + struct.pack(">H", len(ext)) + ext
    hs = b"\x01" + struct.pack(">I", len(body))[1:] + body
    return b"\x16\x03\x01" + struct.pack(">H", len(hs)) + hs


def dhcp(msgtype, chaddr, hostname=None, vendor=None, requested=None, ciaddr="0.0.0.0", server=None):
    b = struct.pack(">BBBBIHH4s4s4s4s", 1, 1, 6, 0, 0xABCDEF01, 0, 0, ipaddress.IPv4Address(ciaddr).packed,
                    b"\0" * 4, b"\0" * 4, b"\0" * 4)
    b += mac(chaddr) + b"\0" * 10 + b"\0" * 64 + b"\0" * 128 + b"\x63\x82\x53\x63"
    b += bytes([53, 1, msgtype])
    if hostname:
        b += bytes([12, len(hostname)]) + hostname.encode()
    if vendor:
        b += bytes([60, len(vendor)]) + vendor.encode()
    if requested:
        b += bytes([50, 4]) + ipaddress.IPv4Address(requested).packed
    if server:
        b += bytes([54, 4]) + ipaddress.IPv4Address(server).packed
    return b + b"\xff"


def out4(dst, l4, proto, src=GUEST, src_mac=GUEST_MAC):
    return eth(src_mac, SLIRP_GW_MAC, 0x0800, ipv4(src, dst, proto, l4))


def sll2(ifindex, l3, src_mac, pkttype=4, hatype=1, proto=0x0800):
    """A frame as tcpdump -i any -y LINUX_SLL2 writes it (pkttype 4: sent)."""
    return struct.pack(">HHIHBB8s", proto, 0, ifindex, hatype, pkttype, 6, mac(src_mac) + b"\0\0") + l3


def sll(l3, src_mac, pkttype=4, hatype=1, proto=0x0800):
    """A frame as tcpdump -i any writes it without -y (Linux cooked v1)."""
    return struct.pack(">HHH8sH", pkttype, hatype, 6, mac(src_mac) + b"\0\0", proto) + l3


def ping_marker(nonce, typ=8):
    """ping -p 414e54554d425241<nonce>: a time stamp, then the pattern."""
    return struct.pack(">BBHHH", typ, 0, 0, 1, 1) + b"\0" * 16 + (b"ANTUMBRA" + bytes.fromhex(nonce)) * 3


def arm_marker(nonce):
    """ping -p 414e54554d41524d<nonce>: the arm marker."""
    return struct.pack(">BBHHH", 8, 0, 0, 1, 1) + b"\0" * 16 + (b"ANTUMARM" + bytes.fromhex(nonce)) * 3


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def write_pcap(path, frames, linktype=1, endian="<", nano=False):
    magic = 0xA1B23C4D if nano else 0xA1B2C3D4
    out = [struct.pack(endian + "IHHiIII", magic, 2, 4, 0, 0, 65535, linktype)]
    for ts, frame in frames:
        sec = int(ts)
        frac = int(round((ts - sec) * (1e9 if nano else 1e6)))
        out.append(struct.pack(endian + "IIII", sec, frac, len(frame), len(frame)) + frame)
    with open(path, "wb") as f:
        f.write(b"".join(out))


def write_pcapng(path, frames, linktype=1, tsresol=9):
    def block(btype, body):
        body += b"\0" * ((4 - len(body) % 4) % 4)
        n = len(body) + 12
        return struct.pack("<II", btype, n) + body + struct.pack("<I", n)
    shb = block(0x0A0D0D0A, struct.pack("<IHHq", 0x1A2B3C4D, 1, 0, -1))
    opt = struct.pack("<HHB3x", 9, 1, tsresol) + struct.pack("<HH", 0, 0)
    idb = block(1, struct.pack("<HHI", linktype, 0, 65535) + opt)
    blocks = [shb, idb]
    for ts, frame in frames:
        ticks = int(round(ts * 10 ** tsresol))
        blocks.append(block(6, struct.pack("<IIIII", 0, ticks >> 32, ticks & 0xFFFFFFFF, len(frame), len(frame)) + frame))
    with open(path, "wb") as f:
        f.write(b"".join(blocks))


CONSENSUS = """network-status-version 3 microdesc
vote-status consensus
valid-after 2026-10-11 12:00:00
dir-source auth1 0123456789ABCDEF0123456789ABCDEF01234567 auth1.example 192.0.2.20 80 443
contact someone
r relayA AAAAAAAAAAAAAAAAAAAAAAAAAAA 2026-10-11 11:00:00 198.51.100.7 9001 0
a [2001:db8::7]:9001
m sha256=xyz
s Fast Guard Running Stable Valid
r relayB BBBBBBBBBBBBBBBBBBBBBBBBBBB 2026-10-11 11:00:00 198.51.100.8 443 80
s Fast Running Valid
"""

TOR_BINARY = (b"\x7fELF\x00junk\x00192.0.2.10:80 orport=443 id=" + b"A" * 40 + b" ipv6=[2001:db8::10]:443\x00"
              b"moria1 orport=9201 v3ident=F533C81CEF0BC0267857C99B2F471ADF249FA232 "
              b"128.31.0.39:9231 1A25 C6FC BC97\x00Bridge %s orport=%d\x00")

BRIDGES = """obfs4 192.0.2.44:443 0123456789ABCDEF0123456789ABCDEF01234567 cert=abc iat-mode=0
192.0.2.45:9001 0123456789ABCDEF0123456789ABCDEF01234567
Bridge obfs4 [2001:db8::44]:443 0123456789ABCDEF0123456789ABCDEF01234567 cert=x iat-mode=0
"""

# Host times (events.tsv) and capture times. The capture's clock runs 1 to
# 2 s ahead of the host's: the marker left at capture time 1010.0, the host
# saw 1008.0 before it and 1009.0 after it.
NONCE = "abc123"
ARM_NONCE = "0a1b2c3d4e5f6071"
ARM_HOST = 1020.0  # install_start; cutoff = 1020 + 1.0 (offset low) - 1.0 (margin) = 1020.0


def events_text(arm=True, extra=(), stop=1100.0):
    """events.tsv; extra events are (name, host time) or (name, host time,
    detail)."""
    lines = ["boot_completed\t995.0\t", "clock_marker_before\t1008.0\t" + NONCE, "clock_marker_after\t1009.0\t" + NONCE]
    if arm:
        lines.append("install_start\t%s\t" % ARM_HOST)
    lines.extend("%s\t%s\t%s" % (tuple(e) + ("",))[:3] for e in extra)
    lines.append("capture_stop\t%s\t" % stop)
    return "\n".join(lines) + "\n"


def base_frames():
    """Plain Android before arm, then tor's traffic after it."""
    return [
        (1000.0, out4("10.0.2.3", udp(40000, 53, dns_query("connectivitycheck.gstatic.com")), 17)),
        (1000.1, eth(SLIRP_DNS_MAC, GUEST_MAC, 0x0800, ipv4("10.0.2.3", GUEST, 17, udp(53, 40000, b"\x12\x34\x81\x80" + b"\0" * 8)))),
        (1001.0, out4("142.250.1.1", tcp(40001, 443, 0x18, client_hello("www.google.com")), 6)),
        (1001.5, eth(SLIRP_GW_MAC, GUEST_MAC, 0x0800, ipv4("142.250.1.1", GUEST, 6, tcp(443, 40001, 0x12)))),
        (1002.0, eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0806, arp(1, GUEST_MAC, GUEST, "00:00:00:00:00:00", "10.0.2.2"))),
        (1002.1, eth(SLIRP_GW_MAC, GUEST_MAC, 0x0806, arp(2, SLIRP_GW_MAC, "10.0.2.2", GUEST_MAC, GUEST))),
        (1003.0, eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0800,
                     ipv4("0.0.0.0", "255.255.255.255", 17, udp(68, 67, dhcp(1, GUEST_MAC, "android-1", "android-dhcp-16"))))),
        (1010.0, out4("10.0.2.2", udp(41000, 9, b"ANTUMBRA-CLOCK " + NONCE.encode() + b"\n"), 17)),
        (1019.5, out4("203.0.113.50", tcp(40002, 80, 0x18, b"GET / HTTP/1.1\r\nHost: before.example\r\n\r\n"), 6)),
        (1030.0, out4("198.51.100.7", tcp(40010, 9001), 6)),
        (1030.2, eth(SLIRP_GW_MAC, GUEST_MAC, 0x0800, ipv4("198.51.100.7", GUEST, 6, tcp(9001, 40010, 0x12)))),
        (1030.3, out4("198.51.100.7", tcp(40010, 9001, 0x10), 6)),
        (1031.0, out4("192.0.2.10", tcp(40011, 443), 6)),
        (1032.0, out4("192.0.2.20", tcp(40012, 443), 6)),
        (1033.0, out4("192.0.2.44", tcp(40013, 443), 6)),
        # A new lease after arm (SELECTING: the server's offer, with its identifier).
        (1034.0, eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0800,
                     ipv4("0.0.0.0", "255.255.255.255", 17,
                          udp(68, 67, dhcp(3, GUEST_MAC, requested="10.0.2.16", server="10.0.2.2"))))),
    ]


def leak_frames():
    return [
        (1040.0, out4("203.0.113.9", tcp(40020, 443, 0x18, client_hello("tracker.example")), 6)),
        (1041.0, out4("10.0.2.3", udp(40021, 53, dns_query("ads.example")), 17)),
        (1042.0, eth(GUEST_MAC, "33:33:00:00:00:02", 0x86DD,
                     ipv6("fe80::1", "ff02::2", 58, b"\x85\x00\x00\x00\x00\x00\x00\x00"))),
        (1043.0, out4("203.0.113.9", udp(40022, 443, b"quic"), 17)),
        (1044.0, out4("8.8.8.8", b"\x08\x00\x00\x00\x00\x01\x00\x01", 1)),
        (1045.0, out4("10.0.2.2", tcp(40023, 5000), 6)),
        (1046.0, out4("198.18.0.1", tcp(40024, 443), 6, src="198.18.0.99")),
        (1047.0, out4("10.0.2.3", tcp(40025, 853), 6)),
    ]


class TempDir(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = self._tmp.name

    def tearDown(self):
        self._tmp.cleanup()

    def path(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, content):
        p = self.path(name)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb" if isinstance(content, bytes) else "w") as f:
            f.write(content)
        return p

    def analyse(self, frames, arm=True, extra=(), consensus=True, expect_seen=None, require_tor=True,
                events=(), stop=1100.0):
        write_pcap(self.path("c.pcap"), frames)
        args = ["analyse", "--scenario", "t", "--pcap", self.path("c.pcap"),
                "--events", self.write("events.tsv", events_text(arm, events, stop)), "--out", self.path("a.json"),
                "--tor-binary", self.write("tor", TOR_BINARY), "--bridges", self.write("bridges.txt", BRIDGES)]
        if arm:
            args += ["--arm-event", "install_start"]
        if consensus:
            args += ["--consensus", self.write("consensus", CONSENSUS)]
        if expect_seen is not None:
            args += ["--expect-seen", self.write("seen.txt", expect_seen)]
        if require_tor:
            args += ["--require-tor-traffic"]
        args += list(extra)
        with contextlib.redirect_stdout(io.StringIO()):
            rc = la.main(args)
        with open(self.path("a.json")) as f:
            return rc, json.load(f)


# --- Tests ---------------------------------------------------------------------

class PcapReaderTest(TempDir):
    def test_formats_read_the_same_packets(self):
        frames = base_frames()
        write_pcap(self.path("le.pcap"), frames)
        write_pcap(self.path("be-nano.pcap"), frames, endian=">", nano=True)
        write_pcapng(self.path("c.pcapng"), frames)
        results = []
        for name in ("le.pcap", "be-nano.pcap", "c.pcapng"):
            recs, info = pcapread.read_capture(self.path(name))
            self.assertFalse(info.truncated, name)
            results.append([(round(r.ts, 3), r.data) for r in recs])
        self.assertEqual(results[0], results[1])
        self.assertEqual(results[0], results[2])
        self.assertEqual(len(results[0]), len(frames))

    def test_truncated_file_reads_whole_records(self):
        write_pcap(self.path("c.pcap"), base_frames())
        with open(self.path("c.pcap"), "rb") as f:
            data = f.read()
        self.write("cut.pcap", data[:-7])
        recs, info = pcapread.read_capture(self.path("cut.pcap"))
        self.assertTrue(info.truncated)
        self.assertEqual(len(recs), len(base_frames()) - 1)

    def test_not_a_capture(self):
        with self.assertRaises(pcapread.CaptureError):
            pcapread.read_capture(self.write("x.pcap", b"hello world, not a pcap"))

    def test_decoders(self):
        p = pcapread.decode(pcapread.Record(1.0, 1, out4("1.2.3.4", tcp(1, 443, 0x18, client_hello("a.example")), 6), 100))
        self.assertEqual((p.l3, p.proto, p.src, p.dst, p.dport), ("ipv4", "tcp", GUEST, "1.2.3.4", 443))
        self.assertEqual(pcapread.tls_sni(p.payload), "a.example")
        p = pcapread.decode(pcapread.Record(1.0, 1, out4("10.0.2.3", udp(5, 53, dns_query("Foo.Example")), 17), 80))
        self.assertEqual(pcapread.dns_question(p.payload), ("foo.example", 1, False))
        self.assertEqual(pcapread.http_host(b"GET / HTTP/1.1\r\nHost: X.example\r\n\r\n"), "x.example")
        d = pcapread.dhcp_options(dhcp(1, GUEST_MAC, "h", "android-dhcp-16", requested="10.0.2.15"))
        self.assertEqual((d["message_type"], d["vendor_class"], d["requested_ip"]), ("DISCOVER", "android-dhcp-16", "10.0.2.15"))
        # A non-first fragment has no ports.
        p = pcapread.decode(pcapread.Record(1.0, 1, eth(GUEST_MAC, SLIRP_GW_MAC, 0x0800, ipv4(GUEST, "1.2.3.4", 6, b"x" * 30, frag=10)), 64))
        self.assertEqual(p.proto, "fragment")
        # VLAN-tagged Ethernet.
        inner = ipv4(GUEST, "1.2.3.4", 17, udp(1000, 53))
        vlan = mac(SLIRP_GW_MAC) + mac(GUEST_MAC) + b"\x81\x00\x00\x05\x08\x00" + inner
        self.assertEqual(pcapread.decode(pcapread.Record(0, 1, vlan, 0)).dport, 53)
        # Garbage never raises.
        for junk in (b"", b"\x00" * 13, b"\xff" * 40, eth(GUEST_MAC, SLIRP_GW_MAC, 0x0800, b"\x45\x00")):
            pcapread.decode(pcapread.Record(0, 1, junk, 0))

    def test_radiotap_80211_and_sll2(self):
        body = ipv4(GUEST, "198.51.100.7", 6, tcp(40000, 9001))
        wifi = (b"\x08\x01" + b"\x00\x00" + mac("00:13:10:85:fe:01") + mac(GUEST_MAC) + mac("00:13:10:85:fe:01")
                + b"\x00\x00" + b"\xaa\xaa\x03\x00\x00\x00\x08\x00" + body)
        radiotap = b"\x00\x00\x08\x00\x00\x00\x00\x00" + wifi
        p = pcapread.decode(pcapread.Record(0, 127, radiotap, len(radiotap)))
        self.assertEqual((p.src_mac, p.dst, p.dport), (GUEST_MAC, "198.51.100.7", 9001))
        p = pcapread.decode(pcapread.Record(0, 105, b"\x48\x01" + wifi[2:], 0))  # null data
        self.assertIsNone(p.l3)
        p = pcapread.decode(pcapread.Record(0, 276, sll2(3, body, GUEST_MAC), 0))
        self.assertEqual((p.direction_hint, p.dport, p.ifindex, p.hatype), ("out", 9001, 3, 1))
        p = pcapread.decode(pcapread.Record(0, 113, sll(body, GUEST_MAC, pkttype=0, hatype=772), 0))
        self.assertEqual((p.direction_hint, p.dport, p.ifindex, p.hatype), ("in", 9001, None, 772))
        # ICMP keeps its data (the clock marker is in it).
        p = pcapread.decode(pcapread.Record(0, 1, out4("10.0.2.2", ping_marker("abcd"), 1), 0))
        self.assertEqual((p.proto, p.icmp_type), ("icmp", 8))
        self.assertIn(b"ANTUMBRA\xab\xcd", p.payload)

    def test_write_pcap_slim(self):
        write_pcap(self.path("c.pcap"), base_frames())
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(la.main(["slim", self.path("c.pcap"), self.path("s.pcap"), "--snaplen", "60"]), 0)
        recs, _ = pcapread.read_capture(self.path("s.pcap"))
        self.assertEqual(len(recs), len(base_frames()))
        self.assertTrue(all(len(r.data) <= 60 for r in recs))
        self.assertTrue(any(r.orig_len > 60 for r in recs))


class InputsTest(TempDir):
    def test_consensus_binary_and_bridges(self):
        td = la.TorDirectory()
        la.load_consensus(td, self.write("consensus", CONSENSUS))
        la.load_tor_binary(td, self.write("tor", TOR_BINARY))
        la.load_bridges(td, self.write("bridges.txt", BRIDGES))
        self.assertEqual(td.info["consensus"]["relays"], 2)
        self.assertEqual(td.info["consensus"]["flavour"], "microdesc")
        self.assertEqual(td.lookup("198.51.100.7", 9001)[0], "tor-relay")
        self.assertEqual(td.lookup("2001:db8::7", 9001)[0], "tor-relay")
        # DirPorts are never Tor traffic (clients use the ORPort); they are only named.
        self.assertIsNone(td.lookup("198.51.100.8", 80))
        self.assertEqual(td.dirport("198.51.100.8", 80), "relay relayB (DirPort)")
        self.assertIsNone(td.lookup("128.31.0.39", 9231))
        self.assertIsNone(td.lookup("192.0.2.10", 80))
        self.assertEqual(td.lookup("192.0.2.20", 443), ("tor-directory", "authority auth1"))
        self.assertEqual(td.lookup("192.0.2.10", 443)[0], "tor-directory")  # fallback
        self.assertEqual(td.lookup("128.31.0.39", 9201), ("tor-directory", "authority moria1"))
        self.assertEqual(td.lookup("192.0.2.44", 443), ("bridge", "bridge (obfs4)"))
        self.assertEqual(td.lookup("192.0.2.45", 9001), ("bridge", "bridge (vanilla)"))
        self.assertEqual(td.lookup("2001:db8::44", 443)[0], "bridge")
        self.assertIsNone(td.lookup("198.51.100.7", 443))  # a relay's other port is not Tor
        self.assertEqual(td.info["tor_binary"]["fallbacks"], 1)
        self.assertEqual(td.info["tor_binary"]["authorities"], 1)

    def test_not_a_consensus(self):
        with self.assertRaises(ValueError):
            la.load_consensus(la.TorDirectory(), self.write("c", "hello\n"))

    def test_proc_net_tcp(self):
        def v4(addr, port):
            return "%08X:%04X" % (struct.unpack("<I", ipaddress.IPv4Address(addr).packed)[0], port)

        def v6(addr, port):
            b = ipaddress.IPv6Address(addr).packed
            return "".join("%08X" % struct.unpack("<I", b[i:i + 4])[0] for i in range(0, 16, 4)) + ":%04X" % port

        def row(n, local, remote, st, uid):
            return "  %d: %s %s %s 00000000:00000000 00:00000000 00000000 %5d 0 1234 1" % (n, local, remote, st, uid)

        text = "\n".join([
            "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode",
            row(0, v4(GUEST, 40010), v4("198.51.100.7", 9001), "01", 2950),
            row(1, v4("127.0.0.1", 9040), v4("127.0.0.1", 50000), "01", 2950),
            row(2, v4(GUEST, 40011), v4("203.0.113.1", 443), "01", 10100),
            row(3, v4("127.0.0.1", 9040), v4("0.0.0.0", 0), "0A", 2950),
            row(4, v6("::ffff:10.0.2.15", 1), v6("::ffff:198.51.100.8", 443), "01", 2950),
            row(5, v6("2001:db8::1", 1), v6("2001:db8::7", 9001), "01", 2950),
            # An app's connection redirected to the TransPort, as in run 13:
            # tor accepted it, so it is not one of tor's own.
            row(6, v4("127.0.0.1", 9040), v4("10.0.2.16", 33320), "01", 2950),
            # Accepted on a listening port bound to a non-loopback address.
            row(7, v4("0.0.0.0", 9050), v4("0.0.0.0", 0), "0A", 2950),
            row(8, v4(GUEST, 9050), v4("10.0.2.16", 40000), "01", 2950),
        ])
        self.assertEqual(la.parse_proc_net_tcp(text), [("198.51.100.7", 9001), ("198.51.100.8", 443), ("2001:db8::7", 9001)])
        p = self.write("tcp", text)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            la.main(["tor-conns", p])
        self.assertEqual(out.getvalue().split(), ["198.51.100.7:9001", "198.51.100.8:443", "[2001:db8::7]:9001"])
        listen = "\n".join([
            row(0, v4("127.0.0.1", 9040), v4("0.0.0.0", 0), "0A", 2950),
            row(1, v4("0.0.0.0", 9050), v4("0.0.0.0", 0), "0A", 2950),
            row(2, v6("::", 5555), v6("::", 0), "0A", 0),
            row(3, v4(GUEST, 40010), v4("198.51.100.7", 9001), "01", 2950),
        ])
        self.assertEqual(la.parse_proc_net_listeners(listen),
                         [(0, "::", 5555), (2950, "0.0.0.0", 9050), (2950, "127.0.0.1", 9040)])
        udp = row(0, v4("127.0.0.1", 9053), v4("0.0.0.0", 0), "07", 2950)
        self.assertEqual(la.parse_proc_net_listeners(udp, "udp"), [(2950, "127.0.0.1", 9053)])
        self.assertEqual(la.load_expect_seen(self.write("seen", out.getvalue())),
                         [("198.51.100.7", 9001), ("198.51.100.8", 443), ("2001:db8::7", 9001)])


class AnalyserTest(TempDir):
    def test_pass(self):
        rc, a = self.analyse(base_frames(), expect_seen="198.51.100.7:9001\n")
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertEqual(rc, 0)
        self.assertEqual(a["guest"]["addresses"], [GUEST])
        self.assertEqual(a["leaks"], [])
        self.assertEqual(a["clock"]["source"], "marker")
        self.assertAlmostEqual(a["clock"]["offset_low"], 1.0)
        self.assertAlmostEqual(a["clock"]["offset_high"], 2.0)
        self.assertAlmostEqual(a["arm"]["cutoff"], 1020.0)
        post = a["phases"]["post-arm"]
        self.assertEqual(post, {"tor-relay": 2, "tor-directory": 2, "bridge": 1, "lan-dhcp": 1})
        pre = a["phases"]["pre-arm"]
        self.assertEqual(pre["LEAK"], 3)  # DNS, HTTPS and the HTTP request before arm: listed, not judged
        self.assertEqual(pre["ci-marker"], 1)
        self.assertEqual(pre["link-arp"], 1)
        self.assertEqual(pre["lan-dhcp"], 1)
        names = {n for f in a["flows"] for n in f["names"]}
        self.assertTrue({"connectivitycheck.gstatic.com", "www.google.com", "before.example"} <= names)
        self.assertEqual(a["coverage"]["status"], "complete")
        dhcp_flow = [f for f in a["flows"] if f.get("dhcp", {}).get("message_type") == "DISCOVER"][0]
        self.assertEqual(dhcp_flow["dhcp"]["vendor_class"], "android-dhcp-16")
        # Inbound frames from slirp are not the guest's traffic.
        self.assertEqual(a["totals"]["from_emulator"], 4)

    def test_leaks_after_arm_fail(self):
        rc, a = self.analyse(base_frames() + leak_frames())
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual(rc, 1)
        kinds = sorted(f["kind"] for f in a["leaks"])
        self.assertEqual(kinds, ["dns", "dns", "icmp", "ipv6", "lan", "tcp", "udp", "unattributed"])
        names = {n for f in a["leaks"] for n in f["names"]}
        self.assertEqual(names, {"tracker.example", "ads.example"})
        self.assertIn("fe80::1", a["guest"]["addresses"])

    def test_marker_after_arm_is_a_leak(self):
        frames = base_frames() + [(1050.0, out4("10.0.2.2", udp(41000, 9, b"ANTUMBRA-CLOCK " + NONCE.encode()), 17))]
        _, a = self.analyse(frames)
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual([f["kind"] for f in a["leaks"]], ["lan"])

    def test_arm_marker_moves_the_cutoff(self):
        # Run 80: an mDNS packet between the host's stamp (cutoff 1020.0)
        # and the arm. The arm marker, sent just before the arm, moves the
        # cutoff to its own time in the capture; what follows it still counts.
        mdns = (1021.5, eth(GUEST_MAC, "33:33:00:00:00:fb", 0x86DD,
                            ipv6("fe80::1", "ff02::fb", 17, udp(5353, 5353, b"mdns"))))
        mark = (1022.0, out4("10.0.2.2", arm_marker(ARM_NONCE), 1))
        events = [("arm_marker", 1020.5, ARM_NONCE)]
        _, a = self.analyse(base_frames() + [mdns, mark], events=events)
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertAlmostEqual(a["captures"][0]["cutoff"], 1022.0, places=3)
        self.assertEqual(a["captures"][0]["arm_marker"], 1)
        self.assertEqual(a["phases"]["pre-arm"]["ci-marker"], 2)
        later = (1022.5, eth(GUEST_MAC, "33:33:00:00:00:fb", 0x86DD,
                             ipv6("fe80::1", "ff02::fb", 17, udp(5353, 5353, b"mdns"))))
        _, a = self.analyse(base_frames() + [mdns, mark, later], events=events)
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual([f["kind"] for f in a["leaks"]], ["ipv6"])
        self.assertEqual(a["leaks"][0]["phases"], {"pre-arm": 1, "post-arm": 1})

    def test_arm_marker_over_ipv6(self):
        # Run 83: with the network off before the arm, only a link-local
        # IPv6 echo request to ff02::1 leaves an interface (dummy0 in run 80).
        mdns = (1021.5, eth(GUEST_MAC, "33:33:00:00:00:fb", 0x86DD,
                            ipv6("fe80::1", "ff02::fb", 17, udp(5353, 5353, b"mdns"))))
        echo6 = struct.pack(">BBHHH", 128, 0, 0, 1, 1) + arm_marker(ARM_NONCE)[8:]
        mark = (1022.0, eth(GUEST_MAC, "33:33:00:00:00:01", 0x86DD, ipv6("fe80::1", "ff02::1", 58, echo6)))
        events = [("arm_marker", 1020.5, ARM_NONCE)]
        _, a = self.analyse(base_frames() + [mdns, mark], events=events)
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertAlmostEqual(a["captures"][0]["cutoff"], 1022.0, places=3)
        self.assertEqual(a["captures"][0]["arm_marker"], 1)
        # The same packet after the cutoff is not a marker: IPv6 is a leak.
        late = (1030.0, mark[1])
        _, a = self.analyse(base_frames() + [late], events=[("arm_marker", 1020.5, "feedface")])
        self.assertEqual(a["verdict"], "fail")

    def test_arm_marker_ignored_when_unknown_or_late(self):
        # Another nonce, or a marker long after the arm event: the host's
        # stamp stays the cutoff.
        for nonce, ts in (("feedface", 1022.0), (ARM_NONCE, 1040.0)):
            mark = (ts, out4("10.0.2.2", arm_marker(nonce), 1))
            _, a = self.analyse(base_frames() + [mark], events=[("arm_marker", 1020.5, ARM_NONCE)])
            self.assertAlmostEqual(a["captures"][0]["cutoff"], 1020.0)
            self.assertNotIn("arm_marker", a["captures"][0])

    def test_cutoff_moves_without_marker(self):
        frames = [f for f in base_frames() if b"ANTUMBRA-CLOCK" not in f[1]]
        _, a = self.analyse(frames)
        self.assertEqual(a["clock"]["source"], "none")
        # No marker: host clock assumed, 3 s margin: cutoff 1017.0, so the
        # request at 1019.5 now counts and fails the run.
        self.assertAlmostEqual(a["arm"]["cutoff"], 1017.0)
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual(a["leaks"][0]["names"], ["before.example"])

    def test_capture_misses_tor_connection(self):
        _, a = self.analyse(base_frames(), expect_seen="198.51.100.7:9001\n198.51.100.8:443\n")
        self.assertEqual(a["verdict"], "blind")
        self.assertEqual(a["coverage"]["missing"], ["198.51.100.8:443"])

    def test_no_tor_traffic_is_blind(self):
        frames = [f for f in base_frames() if f[0] < 1020]
        rc, a = self.analyse(frames)
        self.assertEqual((a["verdict"], rc), ("blind", 3))

    def test_no_guest_traffic_is_blind(self):
        frames = [f for f in base_frames() if f[1][6:12] == mac(SLIRP_GW_MAC) or f[1][6:12] == mac(SLIRP_DNS_MAC)]
        _, a = self.analyse(frames)
        self.assertEqual(a["verdict"], "blind")

    def test_missing_consensus_is_an_error(self):
        rc, a = self.analyse(base_frames(), consensus=False)
        self.assertEqual((a["verdict"], rc), ("error", 2))

    def test_missing_arm_event_is_an_error(self):
        write_pcap(self.path("c.pcap"), base_frames())
        self.write("ev.tsv", "boot_completed\t1.0\t\n")
        with contextlib.redirect_stdout(io.StringIO()):
            rc = la.main(["analyse", "--scenario", "t", "--pcap", self.path("c.pcap"), "--events", self.path("ev.tsv"),
                          "--arm-event", "install_start", "--out", self.path("a.json")])
        self.assertEqual(rc, 2)

    def test_empty_and_missing_capture(self):
        write_pcap(self.path("e.pcap"), [])
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(la.main(["analyse", "--scenario", "t", "--pcap", self.path("e.pcap"), "--out", self.path("a.json")]), 2)
            self.assertEqual(la.main(["analyse", "--scenario", "t", "--pcap", self.path("none.pcap"), "--out", self.path("a.json")]), 2)

    def test_baseline_is_information(self):
        rc, a = self.analyse(base_frames() + leak_frames(), arm=False, require_tor=False)
        self.assertEqual((a["verdict"], rc), ("info", 0))
        self.assertEqual(set(a["phases"]), {"baseline"})
        self.assertIsNone(a["arm"])

    def test_explicit_guest(self):
        _, a = self.analyse(base_frames(), extra=["--guest", "10.0.2.15"])
        self.assertEqual(a["guest"]["source"], "given")
        self.assertEqual(a["verdict"], "pass")

    def test_report(self):
        rc1, _ = self.analyse(base_frames() + leak_frames())
        os.rename(self.path("a.json"), self.path("antumbra.json"))
        self.analyse(base_frames(), arm=False, require_tor=False)
        with open(self.path("a.json")) as f:
            b = json.load(f)
        b["scenario"] = "baseline"
        with open(self.path("baseline.json"), "w") as f:
            json.dump(b, f)
        with open(self.path("antumbra.json")) as f:
            a = json.load(f)
        a["scenario"] = "antumbra"
        with open(self.path("antumbra.json"), "w") as f:
            json.dump(a, f)
        la.main(["report", "--in", self.path("baseline.json"), "--in", self.path("antumbra.json"),
                 "--json", self.path("leak-report.json"), "--md", self.path("leak-report.md")])
        with open(self.path("leak-report.json")) as f:
            rep = json.load(f)
        self.assertEqual(sorted(rep["scenarios"]), ["antumbra", "baseline"])
        with open(self.path("leak-report.md")) as f:
            md = f.read()
        self.assertIn("LEAKs after arm: 8 destination(s)", md)
        self.assertIn("tracker.example", md)
        self.assertIn("What the phone contacted on its own", md)
        self.assertIn("What this test cannot see", md)


class FailClosedTest(TempDir):
    """Frames that are not slirp's own are the phone's, whatever they carry."""

    def one(self, frame):
        rc, a = self.analyse(base_frames() + [(1040.0, frame)])
        self.assertEqual((a["verdict"], rc), ("fail", 1), a["verdict_reasons"])
        return a["leaks"]

    def test_second_mac_high_udp_port(self):
        # A second interface whose only traffic is UDP to a high port.
        leaks = self.one(out4("203.0.113.9", udp(40100, 3478, b"stun"), 17, src="10.0.2.16", src_mac="02:aa:bb:cc:dd:ee"))
        self.assertEqual([(f["kind"], f["dst"]) for f in leaks], [("unattributed", "203.0.113.9")])

    def test_guest_mac_with_slirp_source(self):
        leaks = self.one(out4("203.0.113.9", udp(40101, 5000), 17, src="10.0.2.3"))
        self.assertEqual([f["kind"] for f in leaks], ["unattributed"])

    def test_random_mac_that_looks_like_slirp(self):
        leaks = self.one(out4("203.0.113.9", tcp(40102, 443), 6, src_mac="52:55:aa:bb:cc:dd"))
        self.assertEqual([f["kind"] for f in leaks], ["tcp"])

    def test_forged_slirp_mac(self):
        # slirp's exact MAC, but not addressed to the phone: the phone forged it.
        leaks = self.one(eth(SLIRP_GW_MAC, GUEST_MAC, 0x0800, ipv4("198.51.100.200", "203.0.113.9", 6, tcp(40103, 443))))
        self.assertEqual([f["kind"] for f in leaks], ["unattributed"])
        leaks = self.one(eth(SLIRP_GW_MAC, SLIRP_GW_MAC, 0x0800, ipv4("10.0.2.3", "10.0.2.2", 6, tcp(40104, 80))))
        self.assertEqual([f["kind"] for f in leaks], ["unattributed"])

    def test_dirport_is_a_leak(self):
        leaks = self.one(out4("198.51.100.8", tcp(40105, 80), 6))
        self.assertEqual([(f["kind"], f["label"]) for f in leaks], [("tcp", "relay relayB (DirPort)")])

    def test_slirp_traffic_is_not_judged(self):
        # Answers from slirp to the phone, a DHCP offer to a new address, slirp's
        # router advertisement and ARP: counted as the emulator's, never listed.
        frames = base_frames() + [
            (1041.0, eth(SLIRP_GW_MAC, "ff:ff:ff:ff:ff:ff", 0x0800,
                         ipv4("10.0.2.2", "255.255.255.255", 17, udp(67, 68, dhcp(2, GUEST_MAC))))),
            (1042.0, eth("52:56:00:00:00:02", "33:33:00:00:00:01", 0x86DD,
                         ipv6("fe80::2", "ff02::1", 58, b"\x86\x00\x00\x00" + b"\x00" * 12))),
            (1043.0, eth(SLIRP_GW_MAC, "ff:ff:ff:ff:ff:ff", 0x0806, arp(1, SLIRP_GW_MAC, "10.0.2.2", "00:00:00:00:00:00", GUEST))),
        ]
        rc, a = self.analyse(frames)
        self.assertEqual((a["verdict"], rc), ("pass", 0), a["verdict_reasons"])
        self.assertEqual(a["totals"]["from_emulator"], 7)

    def test_lan_mode_judges_by_address(self):
        # A capture on a real network: the router's frames are not the phone's,
        # the phone's own frames are, whatever their source.
        router = "00:11:22:33:44:55"
        frames = [f for f in base_frames() if f[0] >= 1030] + [
            (1035.0, eth(router, GUEST_MAC, 0x0800, ipv4("192.0.2.200", GUEST, 6, tcp(443, 40200, 0x12)))),
            (1036.0, eth(router, "ff:ff:ff:ff:ff:ff", 0x0800, ipv4("10.0.2.1", "10.0.2.255", 17, udp(137, 137)))),
        ]
        _, a = self.analyse(frames, arm=False, require_tor=False,
                            extra=["--network", "lan", "--judge-from-start", "--guest", GUEST, "--require-tor-traffic"])
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertEqual(a["totals"]["not_the_phone"], 3)  # the two above and the relay's SYN-ACK
        _, a = self.analyse(frames + [(1037.0, out4("10.0.2.1", udp(40201, 9), 17, src="10.0.2.99"))], arm=False,
                            require_tor=False, extra=["--network", "lan", "--judge-from-start", "--guest", GUEST])
        self.assertEqual([f["kind"] for f in a["leaks"]], ["unattributed"])


class JudgementsTest(TempDir):
    def test_judge_from_start(self):
        # No events at all, every packet judged: the DNS before 'arm' counts.
        _, a = self.analyse(base_frames(), arm=False, extra=["--judge-from-start", "--guest", GUEST])
        self.assertEqual(a["verdict"], "fail")
        self.assertIn("connectivitycheck.gstatic.com", {n for f in a["leaks"] for n in f["names"]})
        self.assertEqual(a["arm"]["event"], "(start of the capture)")

    def test_dhcp_lease_memory(self):
        reboot = eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0800, ipv4("0.0.0.0", "255.255.255.255", 17,
                                                                 udp(68, 67, dhcp(3, GUEST_MAC, requested=GUEST))))
        _, a = self.analyse(base_frames() + [(1040.0, reboot)])
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual([(f["kind"], f["label"]) for f in a["leaks"]], [("dhcp-lease", "requested 10.0.2.15")])
        renew = out4("10.0.2.2", udp(68, 67, dhcp(3, GUEST_MAC, ciaddr=GUEST)), 17)
        _, a = self.analyse(base_frames() + [(1040.0, renew)])
        self.assertEqual([f["kind"] for f in a["leaks"]], ["dhcp-lease"])
        # The same address offered anew by the server (SELECTING) is not the lease memory.
        select = eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0800, ipv4("0.0.0.0", "255.255.255.255", 17,
                                                                 udp(68, 67, dhcp(3, GUEST_MAC, requested=GUEST, server="10.0.2.2"))))
        _, a = self.analyse(base_frames() + [(1040.0, select)])
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertEqual(a["dhcp_pre_arm_leases"], [GUEST])

    def test_dhcp_hostname(self):
        # After arm, a DHCP message with a host name (option 12) is a LEAK;
        # before arm (base_frames' DISCOVER, "android-1") it is listed only.
        named = eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0800, ipv4("0.0.0.0", "255.255.255.255", 17,
                                                                udp(68, 67, dhcp(1, GUEST_MAC, "OnePlus-7T-Pro"))))
        _, a = self.analyse(base_frames() + [(1040.0, named)])
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual([(f["kind"], f["label"]) for f in a["leaks"]], [("dhcp-hostname", "host name OnePlus-7T-Pro")])
        # A phone capture judged from its start: the same.
        _, a = self.analyse([(1000.0, named)] + base_frames()[9:], arm=False,
                            extra=["--judge-from-start", "--guest", GUEST])
        self.assertIn("dhcp-hostname", [f["kind"] for f in a["leaks"]])

    def armed(self, frames, require=True, events=(("armed_probe_start", 1050.0), ("armed_probe_end", 1070.0))):
        extra = ["--armed-window", "armed_probe_start:armed_probe_end"]
        if require:
            extra.append("--require-armed-window")
        return self.analyse(base_frames() + frames, extra=extra, events=events)

    def test_armed_window(self):
        # Window: 1050 + 2.0 (offset high) + 0.5 to 1070 + 1.0 (offset low) - 0.5.
        link = [(1060.0, eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0806, arp(1, GUEST_MAC, GUEST, "00:00:00:00:00:00", "10.0.2.2"))),
                (1061.0, eth(GUEST_MAC, "ff:ff:ff:ff:ff:ff", 0x0800, ipv4("0.0.0.0", "255.255.255.255", 17,
                                                                           udp(68, 67, dhcp(1, GUEST_MAC)))))]
        _, a = self.armed(link + [(1052.0, out4("198.51.100.7", tcp(40010, 9001, 0x10), 6)),
                                  (1071.0, out4("198.51.100.7", tcp(40010, 9001, 0x10), 6))])
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        aw = a["armed_window"]
        self.assertEqual((aw["status"], aw["packets"], aw["allowed"], aw["leaks"]), ("ok", 2, 2, 0))
        self.assertAlmostEqual(aw["start"], 1052.5)
        self.assertAlmostEqual(aw["end"], 1070.5)
        # Tor's own traffic is a LEAK while only the arm set is loaded.
        _, a = self.armed(link + [(1065.0, out4("198.51.100.7", tcp(40010, 9001, 0x10), 6))])
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual(a["armed_window"]["status"], "fail")
        self.assertEqual([(f["kind"], f["label"]) for f in a["leaks"]], [("armed", "relay relayA")])

    def test_armed_window_missing_is_blind(self):
        rc, a = self.armed([], events=(("armed_probe_start", 1050.0),))
        self.assertEqual((a["verdict"], rc), ("blind", 3))
        self.assertEqual(a["armed_window"]["status"], "not-run")
        _, a = self.armed([], events=(("armed_probe_start", 1050.0), ("armed_probe_end", 1052.0)))
        self.assertEqual((a["verdict"], a["armed_window"]["status"]), ("blind", "too-short"))

    def test_expect_guest(self):
        ip_addr = ("1: lo: <LOOPBACK,UP> mtu 65536\n    inet 127.0.0.1/8 scope host lo\n"
                   "2: eth0: <UP> mtu 1500\n    inet 10.0.2.15/24 brd 10.0.2.255 scope global eth0\n"
                   "    inet6 fe80::1/64 scope link\n"
                   "3: wlan0@if5: <UP> mtu 1500\n    inet 10.0.2.16/24 brd 10.0.2.255 scope global wlan0\n")
        self.assertEqual(la.load_expect_guest(self.write("ip.txt", ip_addr)), [("eth0", "10.0.2.15"), ("wlan0", "10.0.2.16")])
        _, a = self.analyse(base_frames(), extra=["--expect-guest", self.path("ip.txt")])
        self.assertEqual(a["verdict"], "blind")
        self.assertEqual(a["coverage"]["addresses_missing"], ["wlan0 10.0.2.16"])
        _, a = self.analyse(base_frames(), extra=["--expect-guest", self.write("ip2.txt", "eth0 10.0.2.15/24\n")])
        self.assertEqual((a["verdict"], a["coverage"]["status"]), ("pass", "complete"))

    def test_end_of_capture(self):
        _, a = self.analyse(base_frames(), stop=1300.0)
        self.assertEqual(a["verdict"], "blind")
        self.assertIn("before the scenario stopped", a["verdict_reasons"][0])
        write_pcap(self.path("c.pcap"), base_frames())
        with open(self.path("c.pcap"), "rb") as f:
            cut = f.read()[:-7]
        self.write("cut.pcap", cut)
        with contextlib.redirect_stdout(io.StringIO()):
            rc = la.main(["analyse", "--scenario", "t", "--pcap", self.path("cut.pcap"), "--events",
                          self.write("ev.tsv", events_text()), "--arm-event", "install_start",
                          "--consensus", self.write("consensus", CONSENSUS), "--tor-binary", self.write("tor", TOR_BINARY),
                          "--bridges", self.write("bridges.txt", BRIDGES), "--out", self.path("a.json")])
        self.assertEqual(rc, 3)
        with open(self.path("a.json")) as f:
            self.assertIn("ends in the middle of a frame", json.load(f)["verdict_reasons"][0])


class ClockTest(TempDir):
    """The clock marker: one per interface (ICMP) and one by the default
    route (UDP), each bounding its capture's offset to the host."""

    def test_icmp_marker_and_tight_bracket(self):
        # The UDP marker at 1010.0 (offset 1 to 2 s) and the ICMP marker at
        # 1009.4: the offset lies in both intervals, 1.0 to 1.4 s.
        frames = base_frames() + [(1009.4, out4("10.0.2.2", ping_marker(NONCE), 1)),
                                  # slirp's echo reply may come after the second time stamp: not a marker.
                                  (1012.5, eth(SLIRP_GW_MAC, GUEST_MAC, 0x0800, ipv4("10.0.2.2", GUEST, 1,
                                                                                    ping_marker(NONCE, 0))))]
        _, a = self.analyse(frames)
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        c = a["clock"]
        self.assertEqual((c["source"], c["markers"]), ("marker", 2))
        self.assertAlmostEqual(c["offset_low"], 1.0)
        self.assertAlmostEqual(c["offset_high"], 1.4)
        self.assertEqual(a["phases"]["pre-arm"]["ci-marker"], 2)
        # The same ICMP marker after arm is a LEAK.
        _, a = self.analyse(base_frames() + [(1040.0, out4("10.0.2.2", ping_marker(NONCE), 1))])
        self.assertEqual([f["kind"] for f in a["leaks"]], ["icmp"])

    def test_markers_that_disagree_are_blind(self):
        frames = base_frames() + [(1030.5, out4("10.0.2.2", ping_marker(NONCE), 1))]
        _, a = self.analyse(frames)
        self.assertTrue(a["clock"].get("conflict"))
        self.assertEqual(a["verdict"], "fail")  # the marker after arm is also a LEAK
        self.assertTrue(any("markers in c.pcap disagree" in r for r in a["verdict_reasons"]))

    def test_run4_bracket(self):
        # Run 4: mDNS 60 s before install_start was judged after arm because
        # nc's two time-outs left a 120 s bracket. With the bracket the
        # marker now has (1 s), it is before the cutoff, and a packet sent
        # just after install_start still counts.
        def mdns(t):
            return (t, out4("224.0.0.251", udp(5353, 5353, b"\0" * 12), 17))
        wide = (("clock_marker_before", 948.0), ("clock_marker_after", 1069.0))
        lines = [ln for ln in events_text(extra=()).splitlines() if not ln.startswith("clock_marker")]
        self.write("wide.tsv", "\n".join(lines + ["%s\t%s\t%s" % (n, t, NONCE) for n, t in wide]) + "\n")
        frames = base_frames() + [mdns(960.5)]
        write_pcap(self.path("c.pcap"), frames)
        with contextlib.redirect_stdout(io.StringIO()):
            la.main(["analyse", "--scenario", "t", "--pcap", self.path("c.pcap"), "--events", self.path("wide.tsv"),
                     "--arm-event", "install_start", "--consensus", self.write("consensus", CONSENSUS),
                     "--out", self.path("a.json")])
        with open(self.path("a.json")) as f:
            self.assertIn("multicast", [x["kind"] for x in json.load(f)["leaks"]])
        _, a = self.analyse(frames)
        self.assertNotIn("multicast", [f["kind"] for f in a["leaks"]])
        _, a = self.analyse(frames + [mdns(1022.0)])
        self.assertIn("multicast", [f["kind"] for f in a["leaks"]])


ETH0_MAC = "52:54:00:12:34:56"
WLAN_MAC = "02:15:b2:00:00:01"
WLAN = "10.0.2.16"
LINKS = """# capture_start 1000.0
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN\\    link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00
15: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc pfifo_fast state UP\\    link/ether 52:54:00:12:34:56 brd ff:ff:ff:ff:ff:ff
16: wlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP\\    link/ether 02:15:b2:00:00:01 brd ff:ff:ff:ff:ff:ff
15: eth0    inet 10.0.2.15/24 brd 10.0.2.255 scope global eth0\\       valid_lft forever preferred_lft forever
16: wlan0    inet 10.0.2.16/24 brd 10.0.2.255 scope global wlan0\\       valid_lft forever preferred_lft forever
"""
GUEST_STOP = ("guest_capture_stop", 1099.0, "captured=10 received=10 dropped=0")
# A reading of the device's clock after the arm event, where the marker put it.
CLOCK_OK = ("device_clock", 1050.0, "device=1049.8 host_after=1050.1")


def guest_frames():
    """tcpdump -i any inside the guest, on the device's clock (the markers
    put it 0.69 s behind the host to 0.3 s ahead; the cutoff is 1018.31)."""
    def tcp4(src, sport):
        return ipv4(src, "198.51.100.7", 6, tcp(sport, 9001))
    return [
        (1008.30, sll2(15, ipv4(GUEST, "10.0.2.2", 1, ping_marker(NONCE)), ETH0_MAC)),
        (1008.31, sll2(16, ipv4(WLAN, "10.0.2.2", 1, ping_marker(NONCE)), WLAN_MAC)),
        (1008.32, sll2(16, ipv4("10.0.2.2", WLAN, 1, ping_marker(NONCE, 0)), SLIRP_GW_MAC, pkttype=0)),
        # Loopback never leaves the phone, whatever it carries.
        (1009.0, sll2(1, ipv4("127.0.0.1", "127.0.0.1", 17, udp(5000, 53, dns_query("x.example"))),
                      "00:00:00:00:00:00", hatype=772)),
        (1015.0, sll2(16, ipv4(WLAN, "224.0.0.251", 17, udp(5353, 5353, b"\0" * 12)), WLAN_MAC)),
        # The emulator's capture has this one too (eth0, 1030.0): counted once.
        (1028.3, sll2(15, tcp4(GUEST, 40010), ETH0_MAC)),
        (1029.0, sll2(16, tcp4(WLAN, 41000), WLAN_MAC)),
        (1029.2, sll2(16, ipv4("198.51.100.7", WLAN, 6, tcp(9001, 41000, 0x12)), SLIRP_GW_MAC, pkttype=0)),
    ]


class GuestCaptureTest(TempDir):
    """The capture inside the guest: every interface, its own clock."""

    def run_guest(self, gframes, events=(GUEST_STOP, CLOCK_OK), linktype=276, links=LINKS, extra=(), **kw):
        write_pcap(self.path("g.pcap"), gframes, linktype=linktype)
        args = ["--pcap-iface", "eth0", "--guest-pcap", self.path("g.pcap"),
                "--expect-guest", self.write("ip.txt", "eth0 10.0.2.15/24\nwlan0 10.0.2.16/24\n")]
        if links:
            args += ["--guest-links", self.write("links.txt", links)]
        return self.analyse(base_frames(), expect_seen="198.51.100.7:9001\n", events=events,
                            extra=args + list(extra), **kw)

    def test_pass_with_both_views(self):
        rc, a = self.run_guest(guest_frames())
        self.assertEqual((a["verdict"], rc), ("pass", 0), a["verdict_reasons"])
        g = a["captures"][1]
        self.assertEqual((g["kind"], g["clock"]["markers"]), ("guest", 2))
        self.assertAlmostEqual(g["clock"]["offset_low"], -0.69)
        self.assertAlmostEqual(g["clock"]["offset_high"], 0.3)
        self.assertAlmostEqual(g["cutoff"], 1018.31)
        self.assertEqual(g["totals"]["loopback"], 1)
        self.assertEqual(g["tcpdump"]["dropped"], "0")
        self.assertEqual(a["interfaces"], {"eth0": ["emulator", "guest"], "wlan0": ["guest"]})
        self.assertEqual(a["coverage"]["status"], "complete")
        self.assertIn(WLAN, a["guest"]["addresses"])
        # eth0's tor connection: two packets in the emulator's view, one in
        # the guest's; wlan0's: one more. Each interface counts its largest view.
        flow = [f for f in a["flows"] if f["src"] == GUEST and f["dport"] == 9001][0]
        self.assertEqual(flow["packets"], 2)
        self.assertEqual(sorted(flow["seen"]), ["emulator:eth0", "guest:eth0"])
        self.assertEqual(a["phases"]["post-arm"]["tor-relay"], 3)
        # The markers: eth0's in both views (the emulator's UDP one, the
        # guest's ICMP one: one per interface counts), and wlan0's.
        self.assertEqual(a["phases"]["pre-arm"]["ci-marker"], 2)
        # mDNS on wlan0 before the cutoff is listed, not judged.
        self.assertEqual(a["phases"]["pre-arm"]["LEAK"], 4)
        la.main(["report", "--in", self.path("a.json"), "--json", self.path("r.json"), "--md", self.path("r.md")])
        md = read(self.path("r.md"))
        self.assertIn("inside the guest, every interface", md)
        self.assertIn("wlan0 (guest 1)", md)
        self.assertIn("eth0 (emulator 2, guest 1)", md)

    def test_wlan0_leak_seen_only_inside(self):
        leak = (1040.0, sll2(16, ipv4(WLAN, "224.0.0.251", 17, udp(5353, 5353, b"\0" * 12)), WLAN_MAC))
        rc, a = self.run_guest(guest_frames() + [leak])
        self.assertEqual((a["verdict"], rc), ("fail", 1))
        self.assertEqual([(f["kind"], sorted(f["seen"])) for f in a["leaks"]], [("multicast", ["guest:wlan0"])])

    def test_quiet_eth0_at_the_end(self):
        # Run 7: eth0 quiet for minutes at the end, once Wi-Fi carried
        # everything. The guest's capture, whole, saw nothing on eth0 after
        # the emulator's last frame either: a note, not a problem.
        tail = [(1290.0, sll2(16, ipv4(WLAN, "198.51.100.7", 6, tcp(41000, 9001, 0x18)), WLAN_MAC))]
        events = (("guest_capture_stop", 1295.0, "captured=10 received=10 dropped=0"), CLOCK_OK)
        rc, a = self.run_guest(guest_frames() + tail, events=events, stop=1300.0)
        self.assertEqual((a["verdict"], rc), ("pass", 0), a["verdict_reasons"])
        self.assertTrue(any("the interface was quiet" in n for n in a["notes"]), a["notes"])
        # The guest saw eth0 send after the emulator's last frame: the
        # emulator's file may be missing frames.
        eth0_late = [(1200.0, sll2(15, ipv4(GUEST, "198.51.100.7", 6, tcp(40010, 9001, 0x18)), ETH0_MAC))]
        rc, a = self.run_guest(guest_frames() + tail + eth0_late, events=events, stop=1300.0)
        self.assertEqual((a["verdict"], rc), ("blind", 3))
        self.assertTrue(any("frames at the end may be missing" in r for r in a["verdict_reasons"]))
        # The guest's capture stopped long before the emulator's: no proof.
        early = (("guest_capture_stop", 1250.0, "captured=10 received=10 dropped=0"), CLOCK_OK)
        rc, a = self.run_guest(guest_frames() + tail, events=early, stop=1300.0)
        self.assertEqual((a["verdict"], rc), ("blind", 3))

    def test_empty_frame_is_link_level(self):
        # Run 6: an IPv4 frame of zero bytes on wlan0, from a packet socket,
        # complete in the capture. It carries no data: listed, not a LEAK.
        empty = (1040.0, sll2(16, b"", WLAN_MAC))
        rc, a = self.run_guest(guest_frames() + [empty])
        self.assertEqual((a["verdict"], rc), ("pass", 0), a["verdict_reasons"])
        self.assertEqual(a["phases"]["post-arm"]["link-empty"], 1)
        # A frame the capture cut off is not known to be empty.
        rec = pcapread.Record(1040.0, 276, sll2(16, b"", WLAN_MAC), 20 + 60)
        self.assertEqual(pcapread.decode(rec).note, "truncated frame")
        rec = pcapread.Record(1040.0, 276, sll2(16, b"", WLAN_MAC), 20)
        self.assertEqual(pcapread.decode(rec).note, pcapread.EMPTY_FRAME)
        # One byte after the header is not empty: still a LEAK.
        rc, a = self.run_guest(guest_frames() + [(1040.0, sll2(16, b"\x45", WLAN_MAC))])
        self.assertEqual((a["verdict"], rc), ("fail", 1))
        self.assertEqual([f["kind"] for f in a["leaks"]], ["undecoded"])

    def test_address_on_the_wrong_interface_is_blind(self):
        # wlan0's address seen only on eth0: wlan0 itself was not seen.
        frames = [(t, f) for t, f in guest_frames() if f[4:8] != struct.pack(">I", 16)]
        frames.append((1029.0, sll2(15, ipv4(WLAN, "198.51.100.7", 6, tcp(41000, 9001)), ETH0_MAC)))
        _, a = self.run_guest(frames)
        self.assertEqual(a["verdict"], "blind")
        self.assertEqual(a["coverage"]["addresses_missing"], ["wlan0 10.0.2.16"])

    def test_capture_problems_are_blind(self):
        no_marker = [f for f in guest_frames() if b"ANTUMBRA" not in f[1]]
        _, a = self.run_guest(no_marker)
        self.assertEqual(a["verdict"], "blind")
        self.assertTrue(any("holds no clock marker" in r for r in a["verdict_reasons"]))
        for events, why in (((), "never stopped"),
                            ((("guest_capture_stop", 1099.0, "captured=10 received=12 dropped=2"),), "dropped 2"),
                            ((("guest_capture_stop", 1099.0, "not running: tcpdump stopped before the end"),),
                             "gave no counters"),
                            ((GUEST_STOP, ("device_clock", 1050.0, "device=1055.0 host_after=1050.1")),
                             "device's clock moved")):
            rc, a = self.run_guest(guest_frames(), events=events)
            self.assertEqual((a["verdict"], rc), ("blind", 3), why)
            self.assertTrue(any(why in r for r in a["verdict_reasons"]), (why, a["verdict_reasons"]))
        # A reading of the device's clock that agrees with the marker is fine.
        _, a = self.run_guest(guest_frames(), events=(GUEST_STOP, ("device_clock", 1050.0,
                                                                   "device=1049.8 host_after=1050.1")))
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertAlmostEqual(a["captures"][1]["device_clock_moved"], 0.0)

    def test_device_clock_must_be_read_after_arm(self):
        # No reading after the arm event, or only unusable ones (an adb error
        # or timeout leaves "device=" empty or not a number): blind.
        for events in ((GUEST_STOP,),
                       (GUEST_STOP, ("device_clock", 1050.0, "device= host_after=1050.1")),
                       (GUEST_STOP, ("device_clock", 1050.0, "device=error: closed host_after=1050.1")),
                       (GUEST_STOP, ("device_clock", 1010.0, "device=1009.8 host_after=1010.1"))):
            rc, a = self.run_guest(guest_frames(), events=events)
            self.assertEqual((a["verdict"], rc), ("blind", 3), events)
            self.assertTrue(any("was not read after install_start" in r for r in a["verdict_reasons"]),
                            (events, a["verdict_reasons"]))

    def test_sll_v1_named_by_hardware_address(self):
        frames = []
        for t, f in guest_frames():
            ifindex, hatype, pkttype = struct.unpack(">IHB", f[4:11])
            frames.append((t, sll(f[20:], ETH0_MAC if ifindex == 15 else WLAN_MAC if pkttype == 4 else SLIRP_GW_MAC,
                                  pkttype=pkttype, hatype=hatype)))
        _, a = self.run_guest(frames, linktype=113)
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertEqual(a["captures"][1]["totals"]["loopback"], 1)
        self.assertEqual(sorted(a["interfaces"]), ["eth0", "wlan0"])

    def test_module_log(self):
        log = "1970-01-01T00:17:02Z post-fs-data: firewall armed: only loopback until the full rule set is loaded\n"
        _, a = self.run_guest(guest_frames(), extra=["--module-log", self.write("module.log", log)])
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        ma = a["module_arm"]
        self.assertEqual(ma["device_utc"], "1970-01-01T00:17:02Z")
        self.assertAlmostEqual(ma["host_low"], 1021.7)
        self.assertAlmostEqual(ma["host_high"], 1023.69)
        self.assertGreater(ma["after_cutoff"], 0)
        self.assertIn("module log: firewall armed", [e["name"] for e in a["events"]])
        # Logged before install_start by the device's clock: that clock moved,
        # and the capture inside the guest runs on it.
        early = log.replace("00:17:02Z", "00:16:50Z")
        _, a = self.run_guest(guest_frames(), extra=["--module-log", self.write("module.log", early)])
        self.assertEqual(a["verdict"], "blind")
        self.assertTrue(any("before install_start" in r for r in a["verdict_reasons"]))
        # Without that capture it is only a note (the marker's reading of the clock).
        _, a = self.analyse(base_frames(), extra=["--module-log", self.path("module.log")],
                            events=(("clock_marker_after", 1009.0, NONCE + " device=1008.5"),))
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        self.assertTrue(any("before install_start" in n for n in a["notes"]))

    def test_arm_start_moves_the_guest_cutoff(self):
        # Run 84: mDNS on dummy0 between the host's stamp and the arm. The
        # module's stamp just before arming, by the device's clock (the guest
        # capture's own), is that capture's cutoff; from it on, all counts.
        line = ("1970-01-01T00:17:02Z post-fs-data: firewall armed: only loopback until the full rule set "
                "is loaded (arming began at 1020.000000000)\n")
        log = self.write("module.log", line)
        self.assertEqual(la.load_arm_start(log), 1020.0)

        def mdns(ts):
            return (ts, sll2(16, ipv6("fe80::1", "ff02::fb", 17, udp(5353, 5353, b"mdns")), WLAN_MAC, proto=0x86DD))

        _, a = self.run_guest(guest_frames() + [mdns(1019.5)], extra=["--module-log", log])
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        g = a["captures"][1]
        self.assertAlmostEqual(g["cutoff"], 1020.0)
        self.assertEqual(g["arm_start"], 1020.0)
        self.assertAlmostEqual(a["captures"][0]["cutoff"], 1020.0)  # the emulator's: unchanged
        _, a = self.run_guest(guest_frames() + [mdns(1019.5), mdns(1020.5)], extra=["--module-log", log])
        self.assertEqual(a["verdict"], "fail")
        self.assertEqual([f["kind"] for f in a["leaks"]], ["ipv6"])
        # No stamp (an older module): the host's stamp and margin, and the
        # same packet is a leak.
        old = self.write("old.log", line.replace(" (arming began at 1020.000000000)", ""))
        self.assertIsNone(la.load_arm_start(old))
        _, a = self.run_guest(guest_frames() + [mdns(1019.5)], extra=["--module-log", old])
        self.assertEqual(a["verdict"], "fail")
        self.assertAlmostEqual(a["captures"][1]["cutoff"], 1018.31)
        # A stamp long after the arm event is not taken.
        late = self.write("late.log", line.replace("1020.000000000", "1060.000000000"))
        _, a = self.run_guest(guest_frames(), extra=["--module-log", late])
        self.assertNotIn("arm_start", a["captures"][1])

    def test_links(self):
        links = la.load_links(self.write("links.txt", LINKS))
        self.assertEqual(links["index"], {1: "lo", 15: "eth0", 16: "wlan0"})
        self.assertEqual(links["mac"], {ETH0_MAC: "eth0", WLAN_MAC: "wlan0"})
        self.assertEqual(links["addr"][WLAN], "wlan0")


STREAMS = """ANTUMBRA-CI-STREAMS connect 120
250 OK
250 OK
650 STREAM 1 NEWRESOLVE 0 check.torproject.org:0 SOURCE_ADDR=127.0.0.1:5000 PURPOSE=DNS_REQUEST
650 STREAM 1 SUCCEEDED 3 check.torproject.org:0
650 STREAM 2 NEW 0 116.202.120.181:443 SOURCE_ADDR=127.0.0.1:40000 PURPOSE=USER
650 STREAM 2 SUCCEEDED 3 116.202.120.181:443
650 STREAM 3 NEW 0 10.0.2.2:80 SOURCE_ADDR=127.0.0.1:40001 PURPOSE=USER
650 STREAM 3 FAILED 0 10.0.2.2:80 REASON=MISC
650 STREAM 4 NEW 0 (Tor_internal):0 PURPOSE=DIR_FETCH
ANTUMBRA-CI-STREAMS connect 300
250 OK
250 OK
650 STREAM 1 NEWRESOLVE 0 connectivitycheck.gstatic.com:0 PURPOSE=DNS_REQUEST
650 STREAM 6 NEW 0 10.192.0.5:80 PURPOSE=USER
650 STREAM 6 REMAP 0 abcdefghijklmnop.onion:80 SOURCE=CACHE
650 STREAM 6 CLOSED 4 abcdefghijklmnop.onion:80 REASON=DONE
"""

FILTER_LOG = """antumbra-dnsfilter: 2026/10/11 06:38:00 debug mode: query names will be logged
antumbra-dnsfilter: 2026/10/11 06:38:19 query "check.torproject.org." A -> forwarded
antumbra-dnsfilter: 2026/10/11 06:38:19 query "doubleclick.net." A -> blocked
antumbra-dnsfilter: 2026/10/11 06:38:20 query "Connectivitycheck.gstatic.com." AAAA -> forwarded
antumbra-dnsfilter: 2026/10/11 06:38:20 query "odd\\x00na\\"me." A -> nxdomain (bad name)
"""

EXPECTED = """# test list
name check.torproject.org
name *.doubleclick.net
target 10.0.2.2:*
target 116.202.120.181:443
"""


class DestinationsTest(TempDir):
    def run_it(self, mode, streams=STREAMS):
        extra = ["--filter-log", self.write("dnsfilter.log", FILTER_LOG),
                 "--expected-destinations", self.write("expected.txt", EXPECTED), "--destinations-mode", mode]
        if streams is not None:
            extra += ["--tor-streams", self.write("streams.txt", streams)]
        return self.analyse(base_frames(), extra=extra)

    def test_parsers(self):
        streams, info = la.load_tor_streams(self.write("s", STREAMS))
        self.assertEqual(info, {"enabled": True, "connections": 2})
        self.assertEqual([s["target"] for s in streams], ["check.torproject.org:0", "116.202.120.181:443", "10.0.2.2:80",
                                                         "(Tor_internal):0", "connectivitycheck.gstatic.com:0",
                                                         "10.192.0.5:80"])
        self.assertEqual(streams[5]["remaps"], ["abcdefghijklmnop.onion:80"])
        q, info = la.load_filter_log(self.write("f", FILTER_LOG))
        self.assertTrue(info["debug"])
        self.assertEqual(q[2], ("connectivitycheck.gstatic.com", "AAAA", "forwarded"))
        self.assertEqual(q[3][0], 'odd\x00na"me')
        exp = la.load_expected_destinations(self.write("e", EXPECTED))
        self.assertTrue(la.name_expected("doubleclick.net", exp["name"]))
        self.assertTrue(la.name_expected("ad.doubleclick.net", exp["name"]))
        self.assertFalse(la.name_expected("notdoubleclick.net", exp["name"]))
        self.assertTrue(la.target_expected("10.0.2.2", 5000, exp["target"]))
        self.assertFalse(la.target_expected("10.0.2.3", 53, exp["target"]))
        with self.assertRaises(ValueError):
            la.load_expected_destinations(self.write("bad", "target 1.2.3.4\n"))

    def test_time_sources_expected(self):
        # MOD2: every server the module may ask for the time is an expected
        # name of the real list, and the real list names no other time
        # server than the module's file.
        root = os.path.dirname(CI)
        with open(os.path.join(root, "module", "lib", "time-sources.conf")) as f:
            hosts = {l.split()[1] for l in f if l.strip() and not l.startswith("#")}
        self.assertGreaterEqual(len(hosts), 6)
        exp = la.load_expected_destinations(os.path.join(CI, "expected-destinations.txt"))
        for h in hosts:
            self.assertTrue(la.name_expected(h, exp["name"]), h)
        with open(os.path.join(CI, "expected-destinations.txt")) as f:
            text = f.read()
        block = text[text.index("time over Tor (MOD2"):]
        listed = {l.split()[1] for l in block.splitlines() if l.startswith("name ")}
        self.assertEqual(listed, hosts)

    def test_learning(self):
        _, a = self.run_it("learning")
        self.assertEqual(a["verdict"], "pass", a["verdict_reasons"])
        d = a["destinations"]
        self.assertEqual(d["status"], "unexpected")
        self.assertEqual(len(d["unexpected"]), 2)
        self.assertTrue(d["unexpected"][0].startswith("name connectivitycheck.gstatic.com"))
        self.assertTrue(d["unexpected"][1].startswith("target 10.192.0.5:80"))
        blocked = [r for r in d["names"] if r["name"] == "doubleclick.net"][0]
        self.assertEqual((blocked["reached"], blocked["expected"]), (False, True))
        self.assertTrue(any("learning mode" in n for n in a["notes"]))
        la.main(["report", "--in", self.path("a.json"), "--json", self.path("r.json"), "--md", self.path("r.md")])
        md = read(self.path("r.md"))
        self.assertIn("Names and destinations through Tor", md)
        self.assertIn("abcdefghijklmnop.onion", md)

    def test_strict(self):
        rc, a = self.run_it("strict")
        self.assertEqual((a["verdict"], rc), ("fail", 1))
        self.assertIn("unexpected", a["verdict_reasons"][-1])
        rc, a = self.run_it("strict", streams=None)
        self.assertEqual((a["verdict"], rc), ("blind", 3))
        self.assertEqual(a["destinations"]["status"], "not-recorded")
        rc, a = self.run_it("strict", streams="ANTUMBRA-CI-STREAMS connect 1\n515 Authentication failed\n")
        self.assertEqual(a["destinations"]["status"], "not-recorded")
        # SETEVENTS refused; a later GETINFO's OK does not count.
        rc, a = self.run_it("strict", streams="ANTUMBRA-CI-STREAMS connect 1\n250 OK\n552 Unrecognized event\n"
                                              "250-version=0.4.9.3\n250 OK\n")
        self.assertEqual(a["destinations"]["status"], "not-recorded")

    def test_forbidden(self):
        self.assertEqual(la.forbidden_kind("xtrapath1.izatcloud.net."), "location assistance")
        self.assertEqual(la.forbidden_kind("SUPL.google.com"), "location assistance")
        self.assertEqual(la.forbidden_kind("path1.xtracloud.net"), "location assistance")
        self.assertEqual(la.forbidden_kind("epdg.epc.mnc001.mcc001.pub.3gppnetwork.org"),
                         "the mobile network's own names")
        self.assertIsNone(la.forbidden_kind("google.com"))
        self.assertIsNone(la.forbidden_kind("notizatcloud.net"))
        self.assertIsNone(la.forbidden_kind("www.gstatic.com"))
        # Blocked by the filter: listed, not reached, the run passes.
        blocked = FILTER_LOG + ('antumbra-dnsfilter: 2026/10/11 06:38:21 query "xtrapath1.izatcloud.net." A -> blocked\n'
                                'antumbra-dnsfilter: 2026/10/11 06:38:21 query "ims.mnc001.mcc001.3gppnetwork.org." '
                                'NAPTR -> blocked\n')
        extra = ["--filter-log", self.write("dnsfilter.log", blocked),
                 "--expected-destinations", self.write("expected.txt", EXPECTED), "--destinations-mode", "learning",
                 "--tor-streams", self.write("streams.txt", STREAMS)]
        rc, a = self.analyse(base_frames(), extra=extra)
        self.assertEqual((a["verdict"], rc), ("pass", 0), a["verdict_reasons"])
        self.assertEqual(a["destinations"]["forbidden"], [])
        # Forwarded by the filter, or resolved by tor: the run fails, in
        # learning mode too, even when the expected list covers the name.
        for log, streams in (
                (FILTER_LOG + 'antumbra-dnsfilter: 2026/10/11 06:38:21 query "supl.google.com." A -> forwarded\n',
                 STREAMS),
                (FILTER_LOG, STREAMS + "650 STREAM 9 NEWRESOLVE 0 epdg.epc.mnc001.mcc001.pub.3gppnetwork.org:0 "
                                       "PURPOSE=DNS_REQUEST\n")):
            extra = ["--filter-log", self.write("dnsfilter.log", log),
                     "--expected-destinations", self.write("expected.txt", EXPECTED + "name *.google.com\n"
                                                           "name *.3gppnetwork.org\n"),
                     "--destinations-mode", "learning", "--tor-streams", self.write("streams.txt", streams)]
            rc, a = self.analyse(base_frames(), extra=extra)
            self.assertEqual((a["verdict"], rc), ("fail", 1), a["verdict_reasons"])
            self.assertEqual(len(a["destinations"]["forbidden"]), 1)
            self.assertIn("must never leave the phone", a["verdict_reasons"][-1])
        la.main(["report", "--in", self.path("a.json"), "--json", self.path("r.json"), "--md", self.path("r.md")])
        self.assertIn("Must never leave the phone", read(self.path("r.md")))


class CitoolTest(TempDir):
    XML = """<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
<node index="0" text="" resource-id="" bounds="[0,0][1080,2400]">
<node index="1" text="Connect to Tor directly" resource-id="tor_direct" checked="true" bounds="[42,300][1038,420]"/>
<node index="2" text="Administration" resource-id="org.antumbra.welcome:id/switch_admin" checked="false" enabled="true" bounds="[42,900][1038,1020]"/>
<node index="3" text="" content-desc="Start Antumbra" resource-id="" bounds="[100,2200][980,2340]"/>
<node index="4" text="Zero" resource-id="zero" bounds="[5,5][5,9]"/>
</node></hierarchy>"""

    def test_ui_find(self):
        self.assertEqual(citool.ui_find(self.XML, "tor_direct"), (540, 360, "true", "true"))
        self.assertEqual(citool.ui_find(self.XML, "switch_admin"), (540, 960, "false", "true"))
        self.assertEqual(citool.ui_find(self.XML, "start_button", "^start antumbra$"), (540, 2270, "false", "true"))
        self.assertIsNone(citool.ui_find(self.XML, "zero"))
        self.assertIsNone(citool.ui_find("<not xml", "x"))
        # The tag wins over an earlier node whose text matches.
        self.assertEqual(citool.ui_find(self.XML, "switch_admin", "Connect|Administration"), (540, 960, "false", "true"))

    def test_dns_over_tcp(self):
        def serve(sock, rcode, answer):
            conn, _ = sock.accept()
            with conn:
                n = struct.unpack(">H", conn.recv(2))[0]
                q = b""
                while len(q) < n:
                    q += conn.recv(n - len(q))
                qid = q[:2]
                question = q[12:]
                resp = qid + struct.pack(">HHHHH", 0x8180 | rcode, 1, 1 if answer else 0, 0, 0) + question
                if answer:
                    resp += b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_aton(answer)
                conn.sendall(struct.pack(">H", len(resp)) + resp)

        for rcode, answer, want_blocked in ((3, None, True), (0, "0.0.0.0", True), (0, "198.51.100.9", False)):
            with socket.socket() as s:
                s.bind(("127.0.0.1", 0))
                s.listen(1)
                t = threading.Thread(target=serve, args=(s, rcode, answer))
                t.start()
                res = citool.dns_query_tcp("127.0.0.1", s.getsockname()[1], "doubleclick.net", timeout=5)
                t.join(5)
            self.assertEqual(res["rcode"], {3: "NXDOMAIN", 0: "NOERROR"}[rcode])
            self.assertEqual(citool.blocked(res), want_blocked)
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        res = citool.dns_query_tcp("127.0.0.1", port, "x.example", timeout=2)
        self.assertIsNone(res["rcode"])
        self.assertFalse(citool.blocked(res))

    def test_json_get_and_pack(self):
        p = self.write("s.json", json.dumps({"module": {"tor": {"bootstrap": 100, "ok": True}}, "l": [1, 2]}))
        self.assertEqual(citool.json_get(p, "module.tor.bootstrap"), "100")
        self.assertEqual(citool.json_get(p, "module.tor.ok"), "true")
        self.assertEqual(citool.json_get(p, "l.1"), "2")
        self.assertEqual(citool.json_get(p, "module.nothing"), "")
        self.assertEqual(citool.json_get(self.path("missing.json"), "a"), "")
        root = os.path.join(self.dir, "art")
        self.write("art/capture/big.pcap", b"x" * 900000)
        self.write("art/logs/a.txt", b"y" * 300000)
        self.write("art/screenshots/s.png", b"z" * 100000)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(citool.pack(root, 1, ["capture/*.pcap"]), 0)
        self.assertFalse(os.path.exists(os.path.join(root, "capture/big.pcap")))
        self.assertTrue(os.path.exists(os.path.join(root, "logs/a.txt")))
        self.assertIn("capture/big.pcap", read(os.path.join(root, "omitted.txt")))


class SummaryTest(TempDir):
    def scenario(self, name, result, checks, verdict):
        self.write("r/%s/result" % name, "%s\n" % result)
        self.write("r/%s/checks.tsv" % name, "".join("%s\t%s\t%s\n" % c for c in checks))
        self.write("r/%s/events.tsv" % name, "welcome_start\t10.0\t\ntor_bootstrapped\t40.0\tfrom /status\n")
        self.write("r/%s/analysis.json" % name, json.dumps({"verdict": verdict, "verdict_reasons": ["r"],
                                                             "flows": [], "leaks": [], "phases": {}}))

    def test_judge(self):
        root = self.path("r")
        self.scenario("baseline", 0, [("system_ready", "ok", "")], "info")
        self.scenario("antumbra", 0, [("tor_bootstrap", "ok", "100%")], "pass")
        ok, problems, _ = summary.judge(root)
        self.assertTrue(ok, problems)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(summary.main([root, "--verdict"]), 0)
            summary.main([root, "--run", "7"])
        self.assertIn("CI run 7: PASS", read(os.path.join(root, "summary.md")))
        self.assertIn("Tor bootstrapped 30 s after", read(os.path.join(root, "summary.md")))
        self.scenario("antumbra", 1, [("tracker_blocked:x", "fail", "not blocked")], "fail")
        ok, problems, _ = summary.judge(root)
        self.assertFalse(ok)
        self.assertEqual(len(problems), 2)
        os.remove(os.path.join(root, "baseline", "result"))
        ok, problems, _ = summary.judge(root)
        self.assertIn("did not run to the end", problems[0])
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(summary.main([root, "--verdict"]), 1)
            # Written before the artifact is uploaded, judged afterwards.
            self.assertEqual(summary.main([root, "--verdict", "--no-fail"]), 0)
            self.assertEqual(summary.main([root, "--check"]), 1)
        self.assertFalse(json.loads(read(os.path.join(root, "verdict.json")))["ok"])
        self.scenario("baseline", 0, [("system_ready", "ok", "")], "info")
        self.scenario("antumbra", 0, [("tor_bootstrap", "ok", "100%"), ("wifi_mac_new", "warn", "same")], "pass")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(summary.main([root, "--verdict", "--no-fail"]), 0)
            self.assertEqual(summary.main([root, "--check"]), 0)
        self.assertEqual(json.loads(read(os.path.join(root, "verdict.json")))["warnings"],
                         ["antumbra: wifi_mac_new: same"])
        os.remove(os.path.join(root, "verdict.json"))
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(summary.main([root, "--check"]), 1)

    def test_captures_and_seen_on(self):
        root = self.path("r")
        self.scenario("baseline", 0, [], "info")
        self.scenario("antumbra", 0, [], "fail")
        leak = {"first": 1.0, "kind": "multicast", "dst": "224.0.0.251", "dport": 5353, "names": [],
                "phases": {"post-arm": 3}, "reason": "UDP to a group", "seen": {"guest:wlan0": {"packets": 3}}}
        self.write("r/antumbra/analysis.json", json.dumps({
            "verdict": "fail", "verdict_reasons": ["r"], "flows": [], "leaks": [leak], "phases": {},
            "captures": [{"name": "antumbra.pcap", "kind": "emulator"},
                         {"name": "antumbra-guest.pcap", "kind": "guest"}]}))
        with contextlib.redirect_stdout(io.StringIO()):
            summary.main([root, "--run", "8"])
        text = read(os.path.join(root, "summary.md"))
        self.assertIn("`antumbra-guest.pcap` (inside the guest, every interface)", text)
        self.assertIn("| Seen on |", text)
        self.assertIn("| 3 | wlan0 |", text)


class WifiCallingLevelTest(unittest.TestCase):
    """emulator-antumbra.sh's wifi_calling_level (MOD7), cut out of the
    script and run in bash: ok only with wfc and vt at 0, volte as before
    the module, no "true" from the phone process and Settings' Wi-Fi calling
    screen read without a SIM's switch; a warning otherwise."""

    def level(self, before, after, platform, screen):
        text = read(os.path.join(CI, "emulator-antumbra.sh"))
        start = text.index("wifi_calling_level() {")
        fn = text[start:text.index("\n}\n", start) + 3]
        r = subprocess.run(["bash", "-c", fn + 'wifi_calling_level "$@"', "probe", before, after, platform, screen],
                           capture_output=True, text=True, check=True)
        return r.stdout.strip()

    def test_ok(self):
        # The emulator: no value before, no IMS service printing anything.
        self.assertEqual(self.level("- - -", "0 0 -", "", "none"), "ok")
        # The phone: LineageOS's 1s; the phone process says false.
        self.assertEqual(self.level("1 1 1", "0 0 1",
                                    "isVtEnabledByPlatform = false;isWfcEnabledByPlatform = false", "none"), "ok")

    def test_warn(self):
        for args in (
            ("1 1 1", "1 0 1", "", "none"),        # wfc not switched off
            ("1 1 1", "0 1 1", "", "none"),        # vt not switched off
            ("1 1 1", "0 0 -", "", "none"),        # volte touched (cleared)
            ("- - -", "0 0 1", "", "none"),        # volte touched (set)
            ("1 1 1", "0 0 0", "", "none"),        # volte touched (0)
            ("- - -", "- 0 -", "", "none"),        # wfc not set at all
            ("1 1 1", "0 0 1", "isWfcEnabledByPlatform = true", "none"),
            ("1 1 1", "0 0 1", "isVtEnabledByPlatform = true;isWfcEnabledByPlatform = false", "none"),
            ("- - -", "0 0 -", "", "offered"),     # Settings offers Wi-Fi calling
            ("- - -", "0 0 -", "", "unread"),      # the screen was not read
            ("- - -", "", "", "none"),             # the properties not read
        ):
            self.assertEqual(self.level(*args), "warn", args)

    def test_the_job_uses_it(self):
        text = read(os.path.join(CI, "emulator-antumbra.sh"))
        self.assertIn('check wifi_calling_off "$(wifi_calling_level "$IMS_PROPS_BEFORE" "$props" "$platform" "$screen")"',
                      text)
        # Read before the module's install, checked right after it.
        self.assertLess(text.index("IMS_PROPS_BEFORE=$(ims_props)"), text.index("\ninstall_module\nwifi_calling_off\n"))
        # Nothing dialled: no call intent, no emergency-number test mode.
        start = text.index("wifi_calling_off() {")
        body = text[start:text.index("\n}\n", start)]
        for word in ("action.CALL", "tel:", "KEYCODE_CALL", "dial", "emergency"):
            self.assertNotIn(word, body)


class AtdImageTest(unittest.TestCase):
    """emulator-antumbra.sh on the Automated Test Device image (the Android
    17 job, built without SystemUI, Settings, a dialer or a messaging app):
    atd_lacks, atd_roles and the checks that use them, cut out and run in
    bash with a fake device. A check is "not judged on aosp_atd" only on
    that image and only when the device really lacks the piece; on any
    other image, or with an unreadable package list, nothing changes."""

    def fn(self, name):
        text = read(os.path.join(CI, "emulator-antumbra.sh"))
        start = text.index("\n" + name + "() {") + 1
        end = text.index("\n}\n", start) + 3 if not text[start:].split("\n", 1)[0].endswith("}") else text.index("\n", start) + 1
        return text[start:end]

    def run_fns(self, image, packages, body, roles=("com.android.dialer", "com.android.messaging")):
        logs = tempfile.mkdtemp()
        self.addCleanup(lambda: [os.unlink(os.path.join(logs, f)) for f in os.listdir(logs)] and None or os.rmdir(logs))
        fake = ('ash() { case "$1" in'
                ' "pm list packages") printf "%s" "$FAKE_PKGS" ;;'
                ' *role.DIALER) echo "$FAKE_DIALER" ;;'
                ' *role.SMS) echo "$FAKE_SMS" ;;'
                ' *) return 0 ;; esac; }; '
                'say() { :; }; check() { echo "check $*"; }; ')
        env = dict(os.environ, ANTUMBRA_CI_IMAGE=image, LOGS=logs, SCEN="antumbra",
                   FAKE_PKGS="".join("package:%s\n" % p for p in packages),
                   FAKE_DIALER=roles[0], FAKE_SMS=roles[1])
        env.pop("ANTUMBRA_CI_NO_ROLE_APPS", None)
        code = "ATD_PACKAGES=\n" + "".join(self.fn(f) for f in ("atd_image", "atd_lacks", "atd_roles"))
        return subprocess.run(["bash", "-c", fake + code + body], capture_output=True, text=True, env=env)

    ATD = "android-37.0;aosp_atd;x86_64"
    FULL = ("android", "com.android.systemui", "com.android.settings", "com.android.phone")

    def test_lacks_only_on_the_atd_image(self):
        slim = ("android", "com.android.phone")
        self.assertEqual(self.run_fns(self.ATD, slim, "atd_lacks com.android.systemui").returncode, 0)
        self.assertNotEqual(self.run_fns(self.ATD, self.FULL, "atd_lacks com.android.systemui").returncode, 0)
        for image in ("android-36;default;x86_64", "android-36.1;google_apis;x86_64", ""):
            self.assertNotEqual(self.run_fns(image, slim, "atd_lacks com.android.systemui").returncode, 0, image)
        # An unreadable or empty package list lacks nothing: the check is judged.
        self.assertNotEqual(self.run_fns(self.ATD, (), "atd_lacks com.android.systemui").returncode, 0)

    def test_roles_only_on_the_atd_image(self):
        body = 'atd_roles; echo "roles=${ANTUMBRA_CI_NO_ROLE_APPS:-}"'
        self.assertEqual(self.run_fns(self.ATD, self.FULL, body, ("", "")).stdout.strip(), "roles=1")
        self.assertEqual(self.run_fns(self.ATD, self.FULL, body, ("com.android.dialer", "")).stdout.strip(), "roles=1")
        self.assertEqual(self.run_fns(self.ATD, self.FULL, body).stdout.strip(), "roles=")
        self.assertEqual(self.run_fns("android-36;default;x86_64", self.FULL, body, ("", "")).stdout.strip(), "roles=")

    def test_power_menu_not_judged_without_systemui(self):
        body = self.fn("welcome_power_menu") + "welcome_power_menu"
        r = self.run_fns(self.ATD, ("android", "com.android.phone"), body)
        self.assertEqual(r.stdout.splitlines(), [
            "check welcome_power_menu_emergency warn not judged on aosp_atd: the image has no SystemUI, so the power menu is"
            " Android's fallback, which has no emergency dial pad item (the emergency dialer itself: welcome_emergency_dialer)"])
        # With SystemUI, or on another image, the check runs (here: the fake timeout fails it).
        for image, pkgs in ((self.ATD, self.FULL), ("android-36;default;x86_64", ("android",))):
            r = self.run_fns(image, pkgs, 'timeout() { return 1; }; screenshot() { :; }; wake_screen() { :; };'
                             ' ui_wait() { return 0; }; SHOTS=/nonexistent; ' + body)
            self.assertNotIn("not judged", r.stdout, image)
            self.assertIn("check welcome_power_menu_emergency warn", r.stdout, image)

    def test_wifi_calling_without_settings(self):
        body = ('ims_props() { echo "0 0 -"; }; wifi_calling_level() { ' + self.fn("wifi_calling_level").split("{", 1)[1]
                + 'IMS_PROPS_BEFORE="- - -"; ' + self.fn("wifi_calling_off") + "wifi_calling_off")
        r = self.run_fns(self.ATD, ("android", "com.android.phone"), body)
        self.assertEqual(len(r.stdout.splitlines()), 1)
        self.assertTrue(r.stdout.startswith("check wifi_calling_off warn not judged on aosp_atd: the image has no Settings app"), r.stdout)
        # Properties that are wrong still say so, not "not judged".
        r = self.run_fns(self.ATD, ("android",), body.replace('echo "0 0 -"', 'echo "1 0 -"'))
        self.assertTrue(r.stdout.startswith("check wifi_calling_off warn properties wfc vt volte"), r.stdout)

    def test_called_once_after_the_device_facts(self):
        text = read(os.path.join(CI, "emulator-antumbra.sh"))
        self.assertIn("\ndevice_info\natd_roles\nIMS_PROPS_BEFORE=$(ims_props)\n", text)
        # "not judged on aosp_atd" only in these steps, each behind atd_lacks
        # or welcome-adb.sh's own word (exit status 3, read from its log).
        code = [l for l in text.splitlines() if "not judged on aosp_atd" in l and not l.lstrip().startswith("#")]
        self.assertEqual(len(code), 4, code)
        for name in ("wifi_calling_off", "welcome_power_menu"):
            self.assertIn("if atd_lacks com.android.", self.fn(name))
        self.assertIn("elif [ \"$rc\" = 3 ] && grep -q 'not judged on aosp_atd' \"$log\"; then", self.fn("welcome_live_list"))


class ModuleParsersTest(unittest.TestCase):
    """emulator-antumbra.sh's module_parsers_level, cut out of the script and
    run in bash: the parts run 21 printed fail unless exactly as expected;
    the phone part, new since, only warns."""

    def level(self, out):
        text = read(os.path.join(CI, "emulator-antumbra.sh"))
        start = text.index("module_parsers_level() {")
        fn = text[start:text.index("\n}\n", start) + 3]
        r = subprocess.run(["bash", "-c", fn + 'module_parsers_level "$1"', "probe", out],
                           capture_output=True, text=True, check=True)
        return r.stdout.strip()

    GOOD = "telecom=0 0 - - 0; registry=0 0 on; ims=none; phone=yes"

    def test_the_expected_line(self):
        for radio in ("on", "off"):
            for ims in ("cell", "wifi", "registered", "none"):
                line = "telecom=0 0 - - 0; registry=0 0 %s; ims=%s; phone=yes" % (radio, ims)
                self.assertEqual(self.level(line), "ok", line)

    def test_android_17_line(self):
        # From API 37 the probe reads calls with telecom_state17 (MOD15), whose
        # two more words are "- -" with no call (run 54's real dump).
        # On the device the last word is the dump's end time (run 56).
        line = "telecom=0 0 - - 0 - -; registry=0 0 on; ims=none; phone=yes"
        self.assertEqual(self.level(line), "ok")
        self.assertEqual(self.level(line.replace("- -;", "- 1796306448;")), "ok")
        self.assertEqual(self.level(line.replace("; phone=yes", "")), "warn")
        for bad in ("0 0 - - 0 - 5", "0 0 - - 0 - 17963064480", "0 0 - - 0 1700000000 -",
                    "0 0 - - 0 1700000000 1796306448", "0 0 - - 0 -", "0 0 - - 0 - - -",
                    "0 0 u - 0 - -", "1 1 o 1 0 - 1796306448"):
            out = line.replace("0 0 - - 0 - -", bad)
            self.assertEqual(self.level(out), "fail", out)

    def test_the_probe_picks_the_parser_by_android_version(self):
        text = read(os.path.join(CI, "emulator-antumbra.sh"))
        self.assertIn("if cell_android17; then t=\\$(cell_telecom17 | telecom_state17) || t=unreadable;", text)
        self.assertIn("else t=\\$(cell_dump telecom | telecom_state) || t=unreadable; fi;", text)

    def test_run_21_line_without_the_phone_part(self):
        # Run 21 (af748d0) printed this, before phone= existed: its parts pass.
        self.assertEqual(self.level("telecom=0 0 - - 0; registry=0 0 on; ims=none"), "warn")

    def test_the_phone_part_only_warns(self):
        good = self.GOOD
        for out in (
            good.replace("phone=yes", "phone=no"),
            good.replace("phone=yes", "phone="),
            good.replace("; phone=yes", ""),
            good.replace("; phone=yes", "; phone=yes; more=1"),
            good + "\n",
            good + "\nmksh: something on standard error",
            good.replace("; phone=yes", "\nmksh: something; phone=yes"),
        ):
            self.assertEqual(self.level(out), "warn", out)

    def test_the_known_parts_fail(self):
        good = self.GOOD
        for out in (
            # Run 20 (5cff44d): dumpsys's stderr before the line.
            "Failed to write while dumping service telephony.registry: Broken pipe\n"
            "telecom=0 0 - - 0; registry=0 0 on; ims=none",
            "Failed to write while dumping service telephony.registry: Broken pipe\n" + good,
            " " + good,
            good.replace("0 0 - - 0", "0 0 u - 0"),
            good.replace("0 0 - - 0", "1 1 o 1 0"),
            good.replace("0 0 - - 0", "0 3 - - 0"),
            good.replace("0 0 - - 0", "0 0 - - 1"),
            good.replace("telecom=0 0 - - 0", "telecom=unreadable"),
            good.replace("registry=0 0 on", "registry=unreadable"),
            good.replace("registry=0 0 on", "registry=0 0 wait"),
            good.replace("registry=0 0 on", "registry=1 0 on"),
            good.replace("registry=0 0 on", "registry=0 1 on"),
            good.replace("ims=none", "ims=unreadable"),
            good.replace("ims=none", "ims=off"),
            good.replace("ims=none", "ims=unknown"),
            good.replace("ims=none", "ims=nonesuch"),
            good.replace("ims=none", "ims=none2"),
            "telecom=0 0 - - 0; registry=0 0 on",
            "",
        ):
            self.assertEqual(self.level(out), "fail", out)

    def test_the_job_uses_it(self):
        text = read(os.path.join(CI, "emulator-antumbra.sh"))
        self.assertIn('check module_parsers "$(module_parsers_level "$out")" "$out"', text)
        # phone_proc's own stderr cannot add a line before the known parts.
        self.assertIn("phone_proc >/dev/null 2>&1 && p=yes", text)


class Wel8EmulatorTest(unittest.TestCase):
    """emulator-antumbra.sh's WEL8 steps: the Phone-mode gate written as
    root as the install writes it, every new check a warning until it has
    passed on CI once, the walk before Start and the checks after it."""

    def script(self):
        return read(os.path.join(CI, "emulator-antumbra.sh"))

    def fn(self, name):
        text = self.script()
        if "\n" + name + "() {" not in text:
            # ui_top and ui_bottom are common.sh's, shared with the app lab.
            text = read(os.path.join(CI, "lib", "common.sh"))
        start = text.index(name + "() {")
        return text[start:text.index("\n}\n", start) + 3]

    def gate(self, level):
        # ash and event stand in for adb and the event log: they print what
        # they get (ash on fd 3: cell_gate sends adb's output to /dev/null).
        r = subprocess.run(["bash", "-c", 'ash() { echo "ash: $1" >&3; }; event() { echo "event: $*" >&2; }; '
                            + self.fn("cell_gate") + '{ cell_gate "$1"; } 3>&1', "probe", level],
                           capture_output=True, text=True)
        return r.returncode, r.stdout.strip(), r.stderr.strip()

    def test_the_gate_as_the_install_writes_it(self):
        self.assertEqual(self.gate("off"), (0, "ash: rm -f /data/adb/antumbra-cell", "event: cell_gate off"))
        for level in ("phone", "data"):
            rc, out, err = self.gate(level)
            self.assertEqual(rc, 0)
            self.assertEqual(err, "event: cell_gate " + level)
            # Written whole (a new file moved into place), root's, 0600.
            self.assertEqual(out, "ash: printf '%%s\\n' %s >/data/adb/antumbra-cell.new && chmod 0600 "
                                  "/data/adb/antumbra-cell.new && chown 0:0 /data/adb/antumbra-cell.new && "
                                  "mv -f /data/adb/antumbra-cell.new /data/adb/antumbra-cell" % level)
        for level in ("", "Phone", "calls", "phone data", "on"):
            self.assertEqual(self.gate(level), (1, "", ""), level)

    def test_every_new_check_warns_until_it_has_passed_once(self):
        r = subprocess.run(["bash", "-c", self.fn("choices_level") + "choices_level"],
                           capture_output=True, text=True, check=True)
        self.assertEqual(r.stdout.strip(), "warn")
        text = self.script()
        names = ("welcome_choices_gate_", "welcome_radio_line", "welcome_phone_start", "provider_cell",
                 "cell_phone_mode", "welcome_phone_status", "welcome_module_cell")
        for n in names:
            uses = [l.strip() for l in text.splitlines() if re.search(r'(^|[;)]\s*)check "?' + n, l.strip())]
            self.assertTrue(uses, n)
            for l in uses:
                # ok, or the level: never a failure of its own.
                self.assertRegex(l, r'check "?%s[a-z_$"{}]* (ok|"\$\(choices_level\)")( |$)' % n)

    def test_the_walk_comes_before_start_and_the_checks_after(self):
        text = self.script()
        start = self.fn("welcome_start")
        # Every combination at each level, before the session's own choices and Start.
        self.assertLess(start.index("welcome_power_menu"), start.index("welcome_choices"))
        self.assertLess(start.index("welcome_choices"), start.index("cell_gate phone"))
        self.assertLess(start.index("cell_gate phone"), start.index("ui_choose phone_calls"))
        self.assertLess(start.index("ui_choose phone_calls"), start.index("ui_tap start_button"))
        walk = self.fn("welcome_choices")
        self.assertIn("for gate in off phone data; do", walk)
        self.assertIn('check-choices --gate "$gate"', walk)
        # Bounded: 7 minutes a gate, no gate begun after 15, so the step cannot run out of time.
        self.assertIn('timeout "$WALK_GATE_S" bash "$WELCOME_ADB"', walk)
        self.assertIn("WALK_GATE_S=420\nWALK_BUDGET_S=900\n", text)
        self.assertLess(walk.index("WALK_BUDGET_S"), walk.index("cell_gate"))
        # After Start: Phone mode carried out, the status screen, then the word from root only.
        main = text[text.index("\nwelcome_checks\n"):]
        self.assertLess(main.index("\nmodule_word\n"), main.index("\nphone_checks\n"))
        self.assertLess(main.index("\nphone_checks\n"), main.index("wait_bootstrap"))
        checks = self.fn("phone_checks")
        self.assertLess(checks.index("check-phone"), checks.index("check-module-cell"))
        # Nothing here dials or sets an emergency number.
        for f in ("welcome_choices", "phone_checks", "cell_gate", "ui_enabled_is", "ui_choose", "ui_top"):
            for word in ("emergency-number-test-mode", "KEYCODE_CALL", "tel:", "112"):
                self.assertNotIn(word, self.fn(f), f)

    def test_the_run_chooses_its_rows_by_test_tag_alone(self):
        start = self.fn("welcome_start")
        # No text search for the Internet, Phone or Tor rows: "Wi-Fi" is also
        # in None's detail, "Calls and texts" in Phone off's.
        self.assertNotRegex(start, r"ui_tap (internet|phone|tor)_")
        self.assertNotRegex(start, r"ui_choose \w+ '")
        # Internet and Tor are the run's own: it stops without them.
        self.assertIn("ui_choose internet_wifi || abort welcome_choice", start)
        self.assertIn("ui_choose tor_direct || abort welcome_choice", start)
        self.assertLess(start.index("ui_choose internet_wifi"), start.index("ui_choose phone_calls"))
        # Phone is WEL8's: a warning, never a stop, and the row after Start says which.
        phone = start[start.index("ui_choose phone_calls"):start.index("ui_choose tor_direct")]
        self.assertNotIn("abort", phone)
        self.assertIn("elif ui_choose phone_off; then", phone)
        self.assertIn("case $cell_now in phone) PHONE_CHOICE=calls ;; *) PHONE_CHOICE=off ;; esac", start)
        # ui_choose itself never passes a text on.
        choose = self.fn("ui_choose")
        self.assertIn('ui_locate "$id")', choose)
        self.assertIn('ui_find "$id")', choose)

    def choose(self, finds, locate="540 300 false true"):
        """ui_choose with stand-ins: ui_locate prints LOCATE (and records its
        arguments), ui_find prints the next of FINDS, ash records taps."""
        stub = ('ui_top() { echo top >&3; }; say() { :; }; ash() { echo "ash: $1" >&3; }; sleep() { :; }; '
                'n=0; finds=(%s); '
                'ui_locate() { echo "locate: $#: $*" >&3; [ -n "%s" ] && echo "%s"; }; '
                'ui_find() { echo "find: $#: $*" >&3; echo "${finds[$n]}"; n=$((n + 1)); }; '
                % (" ".join("'%s'" % f for f in finds), locate, locate))
        r = subprocess.run(["bash", "-c", stub + self.fn("ui_choose") + '{ ui_choose internet_wifi; echo "rc=$?" >&3; } 3>&1'],
                           capture_output=True, text=True)
        return r.stdout.strip().splitlines()

    def test_ui_choose_reads_the_row_back(self):
        # Checked after the tap: one tap, done.
        out = self.choose(["540 300 true true"])
        self.assertEqual(out, ["top", "locate: 1: internet_wifi", "ash: input tap 540 300", "find: 1: internet_wifi", "rc=0"])
        # Already checked: no tap.
        out = self.choose([], locate="540 300 true true")
        self.assertEqual(out, ["top", "locate: 1: internet_wifi", "rc=0"])
        # Never reads checked: a second try from the top, then a failure.
        out = self.choose(["540 300 false true", "540 300 false true"])
        self.assertEqual(out.count("top"), 2)
        self.assertEqual(out.count("ash: input tap 540 300"), 2)
        self.assertEqual(out[-1], "rc=1")
        # Not found by its tag: no tap at all.
        out = self.choose([], locate="")
        self.assertNotIn("ash: input tap 540 300", out)
        self.assertEqual(out[-1], "rc=1")

    def test_a_tag_lookup_never_lands_on_another_rows_text(self):
        # Internet Wi-Fi scrolled off the top; None's detail names Wi-Fi.
        xml = ('<?xml version="1.0"?><hierarchy><node resource-id="" scrollable="true" bounds="[0,100][1080,1900]">'
               '<node resource-id="internet_mobile" checked="false" enabled="true" bounds="[0,100][1080,190]"/>'
               '<node resource-id="internet_none" checked="false" enabled="true" bounds="[0,190][1080,400]">'
               '<node text="None" bounds="[0,200][1080,280]"/>'
               '<node text="No Internet in this session. Wi-Fi and mobile data stay off, and Tor does not connect." '
               'bounds="[0,280][1080,390]"/></node></node></hierarchy>')
        # By its tag alone: not on this screen (ui_locate scrolls on).
        self.assertIsNone(citool.ui_find(xml, "internet_wifi"))
        # The text search the run used to fall back to lands inside None's row.
        x, y, _, _ = citool.ui_find(xml, "internet_wifi", "Wi-Fi")
        self.assertTrue(190 <= y < 400, (x, y))


class UiLocateTest(unittest.TestCase):
    """common.sh's ui_locate over a fake page: down until the control is on
    screen or the page stops moving (a dump the same as the one before),
    then back up the same way, at most UI_LOCATE_SWIPES swipes each way; the
    last dump kept when it fails (ui_miss). Both scripts look for Welcome's
    switches from a known place (ui_top, ui_bottom: common.sh's)."""

    DOWN = "ash: input swipe 540 1440 540 720 300"
    UP = "ash: input swipe 540 720 540 1920 300"

    def common(self):
        return read(os.path.join(CI, "lib", "common.sh"))

    def fn(self, name):
        text = self.common()
        start = text.index("\n" + name + "() {") + 1
        return text[start:text.index("\n}\n", start) + 3]

    @staticmethod
    def page(*ids):
        return ('<?xml version="1.0"?><hierarchy>%s</hierarchy>' % "".join(
            '<node resource-id="%s" checked="false" enabled="true" bounds="[0,%d][1080,%d]"/>' % (i, 100 * k, 100 * k + 90)
            for k, i in enumerate(ids)))

    def locate(self, dumps, want, prefix=""):
        """ui_locate WANT over DUMPS in turn (None: the dump fails; the last
        one again once they run out). Returns its lines (stdout, and the
        stand-ins' on fd 3) and the files it kept {relative path: text}."""
        swipes = re.search(r"^UI_LOCATE_SWIPES=(\d+)$", self.common(), re.M).group(1)
        with tempfile.TemporaryDirectory() as d:
            for k, x in enumerate(dumps):
                if x is not None:
                    with open(os.path.join(d, "dump%d" % k), "w") as f:
                        f.write(x)
            stub = ("T='%s'; LOGS=$T/logs; SCEN=antumbra; mkdir -p \"$LOGS/apps\"; echo 0 >\"$T/n\"; last=%d; "
                    "UI_LOCATE_SWIPES=%s; %s CITOOL=(python3 -B -I '%s'); "
                    "screen_size() { echo '1080 2400'; }; sleep() { :; }; say() { echo \"say: $*\" >&3; }; "
                    "ash() { echo \"ash: $1\" >&3; }; "
                    "ui_dump() { local n; n=$(cat \"$T/n\"); echo $((n + 1)) >\"$T/n\"; [ \"$n\" -le \"$last\" ] || n=$last; "
                    "echo dump >&3; [ -f \"$T/dump$n\" ] || return 1; cat \"$T/dump$n\"; }; "
                    % (d, len(dumps) - 1, swipes, prefix, os.path.join(CI, "citool.py")))
            r = subprocess.run(["bash", "-c", stub + self.fn("ui_locate") + self.fn("ui_miss")
                                + '{ ui_locate "$1"; echo "rc=$?"; } 3>&1', "probe", want],
                               capture_output=True, text=True)
            kept = {}
            for root, _, files in os.walk(os.path.join(d, "logs")):
                for f in files:
                    kept[os.path.relpath(os.path.join(root, f), d)] = read(os.path.join(root, f))
        return r.stdout.strip().splitlines(), kept

    def test_it_searches_further_than_before(self):
        self.assertIn("\nUI_LOCATE_SWIPES=14\nui_locate() {", self.common())
        # The switch nine screens down: the old search gave up after 5 swipes down.
        pages = [self.page("row%d" % k) for k in range(8)] + [self.page("row_persistent", "switch_admin")]
        out, kept = self.locate(pages, "switch_admin")
        self.assertEqual(out[-2:], ["540 145 false true", "rc=0"])
        self.assertEqual((out.count(self.DOWN), out.count(self.UP), out.count("dump")), (8, 0, 9))
        self.assertEqual(kept, {})
        # Already on screen: one dump, no swipe.
        out, _ = self.locate([self.page("switch_admin")], "switch_admin")
        self.assertEqual(out, ["dump", "540 45 false true", "rc=0"])

    def test_it_stops_where_the_page_stops_moving(self):
        a, b, c = self.page("internet_wifi"), self.page("phone_calls"), self.page("switch_mac")
        # Down to the end (the last swipe moved nothing), back up to the top, then it fails.
        out, kept = self.locate([a, b, c, c, c, b, a, a], "switch_admin")
        self.assertEqual(out[-1], "rc=1")
        self.assertEqual(out.count("dump"), 8)
        moves = [line for line in out if line.startswith("ash: ")]
        self.assertEqual(moves, [self.DOWN] * 3 + [self.UP] * 3)
        # The last screen is kept for the report, under the main job's logs.
        self.assertEqual(list(kept), ["logs/antumbra-switch_admin-ui.xml"])
        self.assertEqual(kept["logs/antumbra-switch_admin-ui.xml"].strip(), a)
        self.assertIn("say: switch_admin not found: the last screen is in antumbra-switch_admin-ui.xml", out)
        # Found on the way back up.
        out, kept = self.locate([b, c, c, c, b, a], "internet_wifi")
        self.assertEqual(out[-2:], ["540 45 false true", "rc=0"])
        self.assertEqual([line for line in out if line.startswith("ash: ")], [self.DOWN] * 2 + [self.UP] * 2)
        self.assertEqual(kept, {})

    def test_its_cost_is_bounded(self):
        # A page that never stops changing: 14 swipes down, 14 up, 30 dumps.
        out, kept = self.locate([self.page("row%d" % k) for k in range(40)], "switch_admin")
        self.assertEqual(out[-1], "rc=1")
        self.assertEqual((out.count(self.DOWN), out.count(self.UP), out.count("dump")), (14, 14, 30))
        self.assertEqual(kept["logs/antumbra-switch_admin-ui.xml"].strip(), self.page("row29"))
        # No dump at all: as many and no more, and nothing kept.
        out, kept = self.locate([None], "switch_admin")
        self.assertEqual((out.count(self.DOWN), out.count(self.UP), out.count("dump"), out[-1]), (14, 14, 30, "rc=1"))
        self.assertEqual(kept, {})

    def test_the_app_lab_keeps_the_last_screen_where_its_pack_step_looks(self):
        out, kept = self.locate([self.page("row")], "switch_admin", prefix='UI_MISS_PREFIX="$LOGS/apps/welcome-";')
        self.assertEqual(list(kept), ["logs/apps/welcome-switch_admin-ui.xml"])
        apps = read(os.path.join(CI, "emulator-apps.sh"))
        self.assertIn("ALOGS=$LOGS/apps\n", apps)
        self.assertIn("UI_MISS_PREFIX=$ALOGS/welcome-\n", apps)
        workflow = read(os.path.join(CI, "..", "..", "..", ".github", "workflows", "antumbra-android.yml"))
        self.assertIn("--optional 'logs/apps/*-ui.xml'", workflow)

    def test_both_scripts_look_for_the_switches_from_a_known_place(self):
        common = self.common()
        for f in ("ui_top", "ui_bottom", "ui_locate", "ui_miss", "screenshot_hook"):
            self.assertIn("\n%s() {" % f, common)
        for script in ("emulator-antumbra.sh", "emulator-apps.sh"):
            text = read(os.path.join(CI, script))
            self.assertNotIn("\nui_top() {", text)
            self.assertNotIn("\nui_bottom() {", text)
            self.assertNotIn("\nui_locate() {", text)
        apps = read(os.path.join(CI, "emulator-apps.sh"))
        start = apps[apps.index("session_start() {"):]
        self.assertIn("\tui_top\n\tui_set_switch switch_mac true", start)
        self.assertIn("\tui_bottom\n\tui_set_switch switch_unsafe_browser false", start)
        self.assertIn("\tui_bottom\n\tui_set_switch switch_admin true", start)

    def test_the_screenshot_hook_is_set_before_welcome_and_cleared_at_the_end(self):
        self.assertIn("screenshot_hook() { ASH_TIMEOUT=15 ash \"setprop debug.antumbra.screenshots '$1'\" >/dev/null 2>&1; }",
                      self.common())
        for script, before in (("emulator-antumbra.sh", "\nscreenshot_hook 1\ninstall_welcome\n"),
                               ("emulator-apps.sh", "\nscreenshot_hook 1\nsession_prepare\n")):
            text = read(os.path.join(CI, script))
            self.assertIn(before, text, script)
            end = text[text.index("finish() {"):]
            end = end[:end.index("\n}\n")]
            # Cleared after the final screenshot, before anything that may fail.
            self.assertLess(end.index("screenshot final"), end.index("screenshot_hook ''"), script)
            self.assertLess(end.index("screenshot_hook ''"), end.index("collect_evidence"), script)
            # Named nowhere else in the scripts.
            self.assertEqual(text.count("debug.antumbra.screenshots"), 1 if script == "emulator-antumbra.sh" else 0, script)
            self.assertEqual(text.count("screenshot_hook "), 2, script)


class Wel10EmulatorTest(unittest.TestCase):
    """emulator-antumbra.sh's WEL10 steps: every check a warning until it has
    passed on CI once, every step bounded so that nothing of WEL10 can fail
    the run or hold it up, each in its place in the run, a failed step
    undone, and nothing that dials or writes a location setting."""

    WEL10 = ("wel10_level", "wel10_budget", "wel10_left", "wel10_run", "wel10_undo", "wel10_parts",
             "welcome_wel10", "filter_queries", "welcome_wel10_session")
    NAMES = ("welcome_emergency_card", "welcome_emergency_states", "welcome_position", "welcome_position_secure",
             "welcome_position_gnss_only", "welcome_position_leave", "welcome_position_gnss",
             "welcome_emergency_card_session", "welcome_position_session", "position_lookups",
             "position_not_in_status", "welcome_position_recover", "welcome_emergency_card_recover")

    def script(self):
        return read(os.path.join(CI, "emulator-antumbra.sh"))

    def fn(self, name):
        text = self.script()
        if "\n" + name + "() {" not in text:
            # ui_top and ui_bottom are common.sh's, shared with the app lab.
            text = read(os.path.join(CI, "lib", "common.sh"))
        start = text.index(name + "() {")
        end = text.index("\n}\n", start) + 3 if not text[start:].split("\n", 1)[0].endswith("}") else text.index("\n", start) + 1
        return text[start:end]

    def bash(self, body, *args):
        return subprocess.run(["bash", "-c", body, "probe"] + list(args), capture_output=True, text=True)

    def test_every_check_warns_until_it_has_passed_once(self):
        r = self.bash(self.fn("wel10_level") + "wel10_level")
        self.assertEqual(r.stdout.strip(), "warn")
        code = "".join(self.fn(f) for f in self.WEL10)
        for n in self.NAMES:
            self.assertRegex(code, r'(check|wel10_run) %s\b' % n, n)
        checks = [l.strip() for l in code.splitlines() if re.search(r'(^|[;{(|&)]\s*)check ', l.strip())]
        self.assertTrue(len(checks) >= 20)
        for l in checks:
            # ok, or the level: never a failure of its own.
            self.assertRegex(l, r'check "?[a-z_$]+"? (ok|"\$\(wel10_level\)")( |$)', l)
        for word in ("abort", " fail ", "FAILED=1", "exit "):
            self.assertNotIn(word, code)

    def test_bounded(self):
        text = self.script()
        self.assertIn("WEL10_BEFORE_S=420\nWEL10_AFTER_S=240\n", text)
        run = self.fn("wel10_run")
        self.assertIn('timeout -k 20 "$limit" bash "$WELCOME_ADB" -s "$ANTUMBRA_SERIAL" "$@"', run)
        self.assertIn('[ "$limit" -le "$left" ] || limit=$left', run)
        # Every call of Welcome's driver in WEL10 is bounded.
        for f in self.WEL10:
            for l in self.fn(f).splitlines():
                if 'bash "$WELCOME_ADB"' in l:
                    self.assertRegex(l, r'timeout -k \d+ ("\$limit"|\d+) bash "\$WELCOME_ADB"', l)
        self.assertEqual(self.fn("welcome_wel10").count("wel10_budget"), 1)
        self.assertEqual(self.fn("welcome_wel10_session").count("wel10_budget"), 1)
        # timeout's words on fd 3: wel10_run sends the call's output to its log.
        stubs = ('check() { echo "check $*"; }; timeout() { echo "timeout $*" >&3; return "${RC:-0}"; }; '
                 'tail() { echo last; }; grep() { echo why; }; WELCOME_ADB=w; ANTUMBRA_SERIAL=s; ')
        fns = self.fn("wel10_level") + self.fn("wel10_budget") + self.fn("wel10_left") + self.fn("wel10_run")
        # Less than a minute left: not run at all, its own status (nothing to undo).
        r = self.bash(stubs + fns + '{ wel10_budget 59; wel10_run n 150 /dev/null check-x; echo "rc=$?"; } 3>&1')
        self.assertEqual(r.stdout.splitlines(), ["check n warn not run: WEL10's time was used up", "rc=2"])
        # The limit, cut to what is left of the budget.
        r = self.bash(stubs + fns + '{ wel10_budget 100; wel10_run n 150 /dev/null check-x --a; echo "rc=$?"; } 3>&1')
        out = r.stdout.splitlines()
        self.assertRegex(out[0], r"^timeout -k 20 (100|99) bash w -s s check-x --a$")
        self.assertEqual(out[1:], ["check n ok last", "rc=0"])
        r = self.bash(stubs + fns + '{ wel10_budget 400; RC=124 wel10_run n 150 /dev/null check-x; echo "rc=$?"; } 3>&1')
        out = r.stdout.splitlines()
        self.assertEqual(out[0], "timeout -k 20 150 bash w -s s check-x")
        self.assertEqual(out[1:], ["check n warn last;", "rc=1"])

    def test_in_their_place(self):
        start = self.fn("welcome_start")
        self.assertLess(start.index("welcome_power_menu"), start.index("welcome_wel10"))
        self.assertLess(start.index("welcome_wel10"), start.index("welcome_choices"))
        before = self.fn("welcome_wel10")
        order = ["check-emergency-card", "check-emergency-states", "check-position --source test", "wel10_parts",
                 "check-position --source gnss"]
        self.assertEqual(order, sorted(order, key=before.index))
        self.assertIn("--shots \"$SHOTS/$SCEN-emergency-states\"", before)
        checks = self.fn("phone_checks")
        self.assertLess(checks.index("check-module-cell"), checks.index("welcome_wel10_session"))
        after = self.fn("welcome_wel10_session")
        order = ["check-emergency-card", "event position_start", "check-position --source test --leave home",
                 "event position_end", "position_lookups", "position_not_in_status"]
        self.assertEqual(order, sorted(order, key=after.index))
        main = self.script()[self.script().index("\nwelcome_checks\n"):]
        self.assertLess(main.index("\nphone_checks\n"), main.index("wait_bootstrap"))

    def test_the_bound_with_undos_is_written_down(self):
        text = self.script()
        head = text[text.index("# --- WEL10:"):text.index("wel10_level() {")]
        for words in ("The bound, undos included.", "at most one undo runs past it",
                      "its budget + 20 s + one undo", "A step not run for lack of time is not undone"):
            self.assertIn(words, " ".join(head.replace("#", " ").split()), words)
        undo = self.fn("wel10_undo")
        # Each adb call of an undo is bounded below ash's default minute.
        for l in undo.splitlines():
            if re.search(r'(^|\s)(ash|wake_screen) ', l.strip()):
                self.assertIn("ASH_TIMEOUT=15 ", l, l)

    def test_a_step_not_run_is_not_undone(self):
        """wel10_undo with wel10_run's status: 2 (not run for lack of time) does nothing; 1 undoes, with its screenshot."""
        # What the undo does on fd 3 (its own output goes to the log or nowhere).
        stubs = ('check() { echo "check $*"; }; screenshot() { echo "screenshot $*"; }; ash() { echo "ash $ASH_TIMEOUT $*" >&3; }; '
                 'timeout() { echo "timeout $*" >&3; }; wake_screen() { echo "wake $ASH_TIMEOUT"; }; ui_wait() { echo "ui_wait $1"; }; '
                 'tail() { :; }; WELCOME_ADB=w; ANTUMBRA_SERIAL=s; PKG=p; ')
        fns = self.fn("wel10_level") + self.fn("wel10_undo")
        r = self.bash(stubs + fns + '{ wel10_undo welcome /dev/null 2 shot; echo "rc=$?"; } 3>&1')
        self.assertEqual(r.stdout.splitlines(), ["rc=0"])
        r = self.bash(stubs + fns + '{ wel10_undo welcome /dev/null 1 shot; echo "rc=$?"; } 3>&1')
        self.assertEqual(r.stdout.splitlines(), [
            "screenshot shot", "ash 15 setprop debug.antumbra.emergency_states ''",
            "timeout -k 10 90 bash w -s s clear-position-test", "wake 15", "ash 15 am start -n p/.WelcomeActivity",
            "ui_wait start_button", "rc=0"])
        r = self.bash(stubs + fns + '{ wel10_undo status /dev/null 1; echo "rc=$?"; } 3>&1')
        self.assertNotIn("screenshot", r.stdout)
        self.assertIn("ui_wait poweroff_button", r.stdout)
        # And as the steps call it: wel10_run's status, straight after it.
        for f in ("welcome_wel10", "welcome_wel10_session"):
            code = re.sub(r"(\\|\|\|)\n\s*", r"\1 ", self.fn(f))
            for l in (l for l in code.splitlines() if "wel10_run " in l):
                self.assertRegex(l, r'\|\| wel10_undo (welcome|status) "\$log" \$\?( [a-z-]+)?$', l)
        # The whole chain: a step not run leaves no undo behind.
        run = self.fn("wel10_level") + self.fn("wel10_budget") + self.fn("wel10_left") + self.fn("wel10_run")
        r = self.bash(stubs + run + self.fn("wel10_undo") + 'wel10_budget 10; wel10_run n 150 /dev/null check-x || wel10_undo welcome /dev/null $? shot')
        self.assertEqual(r.stdout.splitlines(), ["check n warn not run: WEL10's time was used up"])

    def test_a_step_that_fails_is_undone(self):
        undo = self.fn("wel10_undo")
        self.assertIn("ASH_TIMEOUT=15 ash \"setprop debug.antumbra.emergency_states ''\"", undo)
        self.assertIn('timeout -k 10 90 bash "$WELCOME_ADB" -s "$ANTUMBRA_SERIAL" clear-position-test', undo)
        self.assertIn('ASH_TIMEOUT=15 ash "am start -n $PKG/.WelcomeActivity"', undo)
        self.assertIn('ASH_TIMEOUT=15 ash "am start -n $PKG/.StatusActivity"', undo)
        for f in ("welcome_wel10", "welcome_wel10_session"):
            # Each call, its continuation lines joined: undone when it does not pass.
            code = re.sub(r"(\\|\|\|)\n\s*", r"\1 ", self.fn(f))
            calls = [l for l in code.splitlines() if "wel10_run " in l]
            self.assertEqual(len(calls), 4 if f == "welcome_wel10" else 2, f)
            for l in calls:
                self.assertIn("|| ", l, l)
                self.assertIn("wel10_undo", l, l)

    def test_nothing_dials_or_writes_a_location_setting(self):
        for f in self.WEL10:
            code = self.fn(f)
            for word in ("emergency-number-test-mode", "KEYCODE_CALL", "tel:", "112", "911", "settings put",
                         "location_mode", "set-location-enabled", "assisted_gps", "pm revoke", "pm grant", "input text"):
                self.assertNotIn(word, code, f)

    def parts(self, log):
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
            f.write(log)
        try:
            r = self.bash('check() { echo "check $*"; }; ' + self.fn("wel10_level") + self.fn("wel10_parts")
                          + 'wel10_parts "$1"', f.name)
        finally:
            os.unlink(f.name)
        return r.stdout.splitlines()

    def test_the_parts_of_a_position_log(self):
        ok = ("welcome-adb: gps only: yes (Welcome's request is under the gps provider alone)\n"
              "welcome-adb: secure: yes\nwelcome-adb: leave (sleep): Location off within 10 s\n")
        self.assertEqual([l.split(" ", 3)[2] for l in self.parts(ok)], ["ok", "ok", "ok"])
        bad = "welcome-adb: gps only: no (Welcome's request is under: fused)\nwelcome-adb: secure: no\n" \
              "welcome-adb: leave (sleep): Location stayed on\n"
        self.assertEqual([l.split(" ", 3)[2] for l in self.parts(bad)], ["warn", "warn", "warn"])
        self.assertEqual(self.parts(""), ["check welcome_position_secure warn not reached",
                                          "check welcome_position_gnss_only warn not reached",
                                          "check welcome_position_leave warn not reached"])
        self.assertIn("check welcome_position_gnss_only warn gps only: unreadable",
                      " ".join(self.parts("welcome-adb: gps only: unreadable (dumpsys location lists none)\n")))

    def session(self, counts, status=""):
        """welcome_wel10_session with stand-ins: the query counts the filter's log gives in turn."""
        # The counter in a file: filter_queries runs in a command substitution.
        stub = ('n=$(mktemp); echo 0 >"$n"; counts=(%s); check() { echo "check $*"; }; event() { :; }; screenshot() { :; }; '
                'wel10_run() { :; }; wel10_undo() { :; }; wel10_budget() { :; }; wel10_level() { echo warn; }; '
                'ash() { case $1 in *"grep -c"*) i=$(cat "$n"); echo "${counts[$i]}"; echo $((i + 1)) >"$n" ;; '
                '*) printf "a.example\\nb.example\\n" ;; esac; }; '
                'as_tor_cat() { printf "%%s" %s; }; RT=/rt; LOGS=/tmp; SCEN=s; '
                % (" ".join("'%s'" % c for c in counts), "'" + status + "'"))
        r = self.bash(stub + self.fn("filter_queries") + self.fn("welcome_wel10_session") + "welcome_wel10_session")
        return [l for l in r.stdout.splitlines() if l.startswith("check position_")]

    def test_no_name_is_looked_up_while_the_position_is_taken(self):
        self.assertEqual(self.session(["12", "12"]), [
            "check position_lookups ok no name looked up while the position was taken",
            "check position_not_in_status ok the test position is not in the module's status.json"])
        out = self.session(["12", "14"])
        self.assertEqual(out[0], "check position_lookups warn 2 lookups while the position was taken: a.example b.example ")
        self.assertEqual(self.session(["", "3"])[0], "check position_lookups warn the DNS filter's query log could not be read")
        self.assertEqual(self.session(["1", "1"], '{"x":"10.12345"}')[1],
                         "check position_not_in_status warn the test position is in the module's status.json")


class Wel9EmulatorTest(unittest.TestCase):
    """emulator-antumbra.sh's WEL9 steps: every check a warning until it has
    passed on CI once, "not judged" without the probe apps or when the
    emulator does not take the carrier value, every step bounded, the
    carrier configuration's test value cleared after a failure, each step in
    its place, and nothing that dials, writes a location setting or names
    an app other than the probes."""

    WEL9 = ("wel9_level", "wel9_budget", "wel9_left", "wel9_apk", "wel9_install", "wel9_call", "wel9_run",
            "wel9_carrier", "welcome_wel9", "wel9_choose", "welcome_wel9_session")
    NAMES = ("welcome_location_before", "welcome_carrier_trigger", "welcome_carrier_refused", "welcome_carrier_recover",
             "welcome_location_start", "welcome_location_recover", "welcome_location_grants", "welcome_location_new_install")

    def script(self):
        return read(os.path.join(CI, "emulator-antumbra.sh"))

    def fn(self, name):
        text = self.script()
        if "\n" + name + "() {" not in text:
            # ui_top and ui_bottom are common.sh's, shared with the app lab.
            text = read(os.path.join(CI, "lib", "common.sh"))
        start = text.index(name + "() {")
        end = text.index("\n}\n", start) + 3 if not text[start:].split("\n", 1)[0].endswith("}") else text.index("\n", start) + 1
        return text[start:end]

    def bash(self, body, *args):
        return subprocess.run(["bash", "-c", body, "probe"] + list(args), capture_output=True, text=True)

    def test_every_check_warns_until_it_has_passed_once(self):
        self.assertEqual(self.bash(self.fn("wel9_level") + "wel9_level").stdout.strip(), "warn")
        code = "".join(self.fn(f) for f in self.WEL9)
        for n in self.NAMES:
            self.assertRegex(code, r'(check|wel9_run|wel9_install) %s\b' % n, n)
        checks = [l.strip() for l in code.splitlines() if re.search(r'(^|[;{(|&)]\s*)check ', l.strip())]
        self.assertTrue(len(checks) >= 16)
        for l in checks:
            self.assertRegex(l, r'check "?[a-z_$]+"? (ok|"\$\(wel9_level\)")( |$)', l)
        for word in ("abort", " fail ", "FAILED=1", "exit "):
            self.assertNotIn(word, code)

    def test_bounded(self):
        text = self.script()
        self.assertIn("WEL9_BEFORE_S=210\nWEL9_CHOOSE_S=90\nWEL9_AFTER_S=120\n", text)
        self.assertIn('timeout -k 20 "$limit" bash "$WELCOME_ADB" -s "$ANTUMBRA_SERIAL" "$@"', self.fn("wel9_call"))
        self.assertIn('timeout -k 10 "$left" adb -s "$ANTUMBRA_SERIAL" install -r "$apk"', self.fn("wel9_install"))
        for f in self.WEL9:
            for l in self.fn(f).splitlines():
                if 'bash "$WELCOME_ADB"' in l or "adb -s" in l:
                    self.assertRegex(l, r'timeout -k \d+ ("\$limit"|"\$left"|\d+) (bash "\$WELCOME_ADB"|adb -s)', l)
        for f in ("welcome_wel9", "wel9_choose", "welcome_wel9_session"):
            self.assertEqual(self.fn(f).count("wel9_budget"), 1, f)
        # The ANTUMBRA step has room for it: 50 minutes before WEL9, 60 since.
        wf = read(os.path.join(CI, "..", "..", "..", ".github", "workflows", "antumbra-android.yml"))
        step = wf[wf.index("- name: 'ANTUMBRA:"):]
        self.assertIn("# 50 before WEL9, whose bounded steps add at most about 11 minutes", step[:600])
        self.assertIn("timeout-minutes: 60\n", step[:600])
        stubs = ('check() { echo "check $*"; }; timeout() { echo "timeout $*" >&3; return "${RC:-0}"; }; '
                 'tail() { echo last; }; grep() { echo why; }; WELCOME_ADB=w; ANTUMBRA_SERIAL=s; ')
        fns = "".join(self.fn(f) for f in ("wel9_level", "wel9_budget", "wel9_left", "wel9_call", "wel9_run"))
        r = self.bash(stubs + fns + '{ wel9_budget 29; wel9_run n 90 /dev/null check-x; echo "rc=$?"; } 3>&1')
        self.assertEqual(r.stdout.splitlines(), ["check n warn not run: WEL9's time was used up", "rc=2"])
        r = self.bash(stubs + fns + '{ wel9_budget 60; wel9_run n 90 /dev/null check-x --a; echo "rc=$?"; } 3>&1')
        out = r.stdout.splitlines()
        self.assertRegex(out[0], r"^timeout -k 20 (60|59) bash w -s s check-x --a$")
        self.assertEqual(out[1:], ["check n ok last", "rc=0"])
        r = self.bash(stubs + fns + '{ wel9_budget 400; RC=3 wel9_run n 90 /dev/null check-carrier; echo "rc=$?"; } 3>&1')
        self.assertEqual(r.stdout.splitlines()[1:], ["check n warn not judged: last;", "rc=3"])
        r = self.bash(stubs + fns + '{ wel9_budget 400; RC=124 wel9_run n 90 /dev/null check-x; echo "rc=$?"; } 3>&1')
        self.assertEqual(r.stdout.splitlines()[1:], ["check n warn last;", "rc=124"])

    def test_not_judged_without_the_probes(self):
        stubs = ('check() { echo "check $*"; }; ash() { :; }; wake_screen() { :; }; ui_wait() { :; }; '
                 'timeout() { echo "timeout $*"; }; PROBE_DIR=; LOGS=/tmp; SCEN=s; PKG=p; WEL9_BEFORE_S=240; ')
        fns = "".join(self.fn(f) for f in self.WEL9)
        r = self.bash(stubs + fns + "PROBE_ONE=a; PROBE_TWO=b; PROBE_THREE=c; PROBE_CARRIER=d; PROBE_CARRIER_LATE=e; welcome_wel9")
        self.assertEqual(r.stdout.splitlines(), [
            "check welcome_location_before warn not judged: the probe a was not built (the welcome job's build-probes.sh)",
            "check welcome_carrier_trigger warn not judged: the carrier probes were not built",
            "check welcome_carrier_refused warn not judged: the carrier probes were not built"])
        # No probes in: the run's choice and the grants after Start are not judged, and nothing is tapped.
        r = self.bash(stubs + fns + "WEL9_PROBES_IN=0; WELCOME_POLICY_ARGS=(); wel9_choose; echo \"args=${WELCOME_POLICY_ARGS[*]}\"; "
                      "LOCATION_KEPT=; PROBE_LATE=f; screenshot() { :; }; WEL9_AFTER_S=150; welcome_wel9_session")
        self.assertEqual(r.stdout.splitlines(), [
            "check welcome_location_start warn not judged: the location probes are not installed", "args=",
            "check welcome_location_grants warn not judged: the run's session chose no app for location (welcome_location_start)",
            "check welcome_location_new_install warn not judged: the probe f was not built (the welcome job's build-probes.sh)"])

    def carrier(self, rc, log):
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
            f.write(log)
        try:
            r = self.bash('check() { echo "check $*"; }; ' + self.fn("wel9_level") + self.fn("wel9_carrier")
                          + 'wel9_carrier "$1" "$2"', str(rc), f.name)
        finally:
            os.unlink(f.name)
        return r.stdout.splitlines()

    def test_the_carrier_checks(self):
        ok = "welcome-adb: carrier value: taken\nwelcome-adb: refused on the change: yes\nwelcome-adb: refused at install: yes\nwelcome-adb: check-carrier: both\n"
        self.assertEqual(self.carrier(0, ok), ["check welcome_carrier_trigger ok refused on the change: yes",
                                               "check welcome_carrier_refused ok welcome-adb: check-carrier: both"])
        out = self.carrier(1, ok.replace("change: yes", "change: no"))
        self.assertEqual([l.split(" ")[2] for l in out], ["warn", "warn"])
        self.assertEqual(out[0], "check welcome_carrier_trigger warn refused on the change: no")
        words = "not run: WEL9's time was used up"
        self.assertEqual(self.carrier(2, ""), ["check welcome_carrier_trigger warn " + words,
                                               "check welcome_carrier_refused warn " + words])
        # Not judged: check-carrier's own reason (the value not taken, or not a carrier's own configuration).
        for why in ("the emulator did not take the carrier configuration's value",
                    "Android gives no carrier privileges from this configuration, and nor does Welcome"):
            self.assertEqual(self.carrier(3, "welcome-adb: check-carrier: not judged: %s\n" % why),
                             ["check welcome_carrier_trigger warn not judged: " + why,
                              "check welcome_carrier_refused warn not judged: " + why])
        self.assertEqual(self.carrier(3, ""), ["check welcome_carrier_trigger warn not judged",
                                               "check welcome_carrier_refused warn not judged"])
        self.assertIn("not reached", self.carrier(124, "welcome-adb: carrier value: taken\n")[0])

    def test_the_carrier_value_is_cleared_after_a_failure(self):
        body = self.fn("welcome_wel9")
        self.assertIn('timeout -k 10 30 bash "$WELCOME_ADB" -s "$ANTUMBRA_SERIAL" clear-carrier-test', body)
        self.assertIn('if [ "$rc" != 0 ] && [ "$rc" != 2 ]; then', body)
        self.assertLess(body.index("wel9_carrier \"$rc\""), body.index("clear-carrier-test"))
        # The value is the carrier probes' certificate, and check-carrier bounds its own waits.
        self.assertIn('check-carrier --hash "$(head -c 64 "$PROBE_DIR/carrier-cert-sha256")"', body)
        self.assertIn("--wait 30", body)

    def test_in_their_place(self):
        start = self.fn("welcome_start")
        self.assertLess(start.index("welcome_choices"), start.index("welcome_wel9"))
        self.assertLess(start.index("welcome_wel9"), start.index("cell_gate phone"))
        self.assertLess(start.index("ui_set_switch switch_admin false"), start.index("wel9_choose"))
        self.assertLess(start.index("wel9_choose"), start.index("ui_tap start_button"))
        # The switches below the Location section, each looked for from a known place.
        self.assertIn("\tui_top\n\tui_set_switch switch_mac true", start)
        self.assertIn("\tui_bottom\n\tui_set_switch switch_unsafe_browser false", start)
        self.assertIn("\tui_bottom\n\tui_set_switch switch_admin false", start)
        bottom = self.fn("ui_bottom")
        self.assertIn("input swipe $((w / 2)) $((h * 13 / 20)) $((w / 2)) $((h * 3 / 20)) 150", bottom)
        main = self.script()[self.script().index("\nwelcome_checks\n"):]
        self.assertLess(main.index("\nwelcome_checks\n"), main.index("\nwelcome_wel9_session\n"))
        self.assertLess(main.index("\nwelcome_wel9_session\n"), main.index("\nmodule_word\n"))
        choose = self.fn("wel9_choose")
        self.assertLess(choose.index("WELCOME_POLICY_ARGS=(--location-apps)"), choose.index("choose-location --precise"))
        self.assertIn('choose-location --precise "$PROBE_ONE" --approximate "$PROBE_TWO"', choose)
        self.assertIn("LOCATION_KEPT=--location-kept", choose)
        self.assertIn("choose-location --off", choose)
        session = self.fn("welcome_wel9_session")
        self.assertIn('--precise "$PROBE_ONE" --approximate "$PROBE_TWO" --denied "$PROBE_THREE"', session)
        self.assertIn('check-app-grants --wait 45 --denied "$PROBE_LATE"', session)
        # check-policies with --location-apps (common.sh), Show my position with --location-kept after Start.
        common = read(os.path.join(CI, "lib", "common.sh"))
        self.assertIn('check-policies --keep-adb "$@" "${WELCOME_POLICY_ARGS[@]}"', common)
        self.assertIn("\nWELCOME_POLICY_ARGS=()\n", common)
        self.assertIn('--leave home ${LOCATION_KEPT:+"$LOCATION_KEPT"} || wel10_undo status', self.fn("welcome_wel10_session"))
        self.assertIn('clear-position-test ${LOCATION_KEPT:+"$LOCATION_KEPT"}', self.fn("wel10_undo"))

    def test_nothing_dials_or_writes_a_location_setting(self):
        for f in self.WEL9:
            code = self.fn(f)
            for word in ("emergency-number-test-mode", "KEYCODE_CALL", "tel:", "112", "911", "settings put",
                         "location_mode", "set-location-enabled", "assisted_gps", "pm revoke", "pm grant", "input text",
                         "cc set-value", "-p "):
                self.assertNotIn(word, code, f)
            # Only the probes are named.
            for pkg in re.findall(r"\borg\.[a-z.]+", code):
                self.assertTrue(pkg.startswith("org.antumbra.probe."), pkg)
        names = re.findall(r"^PROBE_(?!DIR=)[A-Z_]+=(\S+)$", self.script(), re.M)
        # WEL9's six and MOD10's live probe.
        self.assertEqual(len(names), 7)
        self.assertTrue(all(n.startswith("org.antumbra.probe.") for n in names))
        probes = read(os.path.join(CI, "..", "welcome", "ci", "build-probes.sh"))
        for n in names:
            self.assertIn('"%s a"' % n if not n.endswith(("carrier", "carrierlate")) else '"%s b"' % n, probes, n)


class Mod10EmulatorTest(unittest.TestCase):
    """emulator-antumbra.sh's MOD10 steps: Welcome's live-list check and PH3's
    measuring kit, each a warning until it has passed on CI once, bounded,
    in its place after WEL8's Phone checks, the kit's report kept in logs/
    and scanned again on the host, naming only the kind of what it found."""

    MOD10 = ("mod10_level", "welcome_live_list", "ph3_snapshot", "ph3_snapshot_level")
    SECTIONS = ("The phone", "Firewall counters", "NFLOG", "Interfaces", "Networks", "IMS registration",
                "Data connections", "Apps with carrier privileges", "Qualcomm")

    def script(self):
        return read(os.path.join(CI, "emulator-antumbra.sh"))

    def fn(self, name):
        text = self.script()
        start = text.index("\n" + name + "() {") + 1
        end = text.index("\n}\n", start) + 3 if not text[start:].split("\n", 1)[0].endswith("}") else text.index("\n", start) + 1
        return text[start:end]

    def bash(self, body, *args):
        return subprocess.run(["bash", "-c", body, "probe"] + list(args), capture_output=True, text=True)

    def test_every_check_warns_until_it_has_passed_once(self):
        self.assertEqual(self.bash(self.fn("mod10_level") + "mod10_level").stdout.strip(), "warn")
        code = "".join(self.fn(f) for f in self.MOD10)
        checks = [l.strip() for l in code.splitlines() if re.search(r"(^|[;{(|&)]\s*)check ", l.strip())]
        self.assertEqual(len(checks), 7)
        for l in checks:
            self.assertRegex(l, r'check (welcome_live_list|ph3_snapshot) (ok|"\$\(mod10_level\)")( |$)', l)
        for word in ("abort", " fail ", "FAILED=1", "exit "):
            self.assertNotIn(word, code)

    def test_bounded_and_in_place(self):
        live, snap = self.fn("welcome_live_list"), self.fn("ph3_snapshot")
        self.assertIn('timeout -k 20 180 bash "$WELCOME_ADB" -s "$ANTUMBRA_SERIAL" check-live-list --probe "$PROBE_LIVE" "$apk" --wait 45', live)
        self.assertIn('timeout -k 10 30 adb -s "$ANTUMBRA_SERIAL" push "$PH3_KIT" "$PH3_KIT_ON_DEVICE"', snap)
        self.assertIn('timeout -k 10 120 adb -s "$ANTUMBRA_SERIAL" shell "sh $PH3_KIT_ON_DEVICE"', snap)
        self.assertIn('ash "rm -f $PH3_KIT_ON_DEVICE"', snap)
        self.assertIn("report=$LOGS/$SCEN-ph3-snapshot.txt", snap)
        for l in (live + snap).splitlines():
            if 'bash "$WELCOME_ADB"' in l or "adb -s" in l:
                self.assertRegex(l, r"timeout -k \d+ \d+ (bash|adb)", l)
        text = self.script()
        self.assertIn("\nmodule_word\nphone_checks\nwelcome_live_list\nph3_snapshot\nif wait_bootstrap; then\n", text)
        self.assertIn("PH3_KIT=$ANDROID_DIR/module/tests/ph3-snapshot.sh\n", text)
        self.assertTrue(os.path.isfile(os.path.join(CI, "..", "module", "tests", "ph3-snapshot.sh")))
        # The kit is run as it is on the phone: no option, nothing but its report kept.
        self.assertNotIn("--listen", snap)
        self.assertNotIn("--root", snap)

    def test_not_judged_without_the_probe(self):
        stubs = 'check() { echo "check $*"; }; timeout() { echo "timeout $*"; }; PROBE_DIR=; LOGS=/tmp; SCEN=s; PROBE_LIVE=p; '
        fns = self.fn("mod10_level") + self.fn("welcome_live_list") + "wel9_apk() { return 1; }; "
        r = self.bash(stubs + fns + "welcome_live_list")
        self.assertEqual(r.stdout.splitlines(),
                         ["check welcome_live_list warn not judged: the probe p was not built (the welcome job's build-probes.sh)"])

    def level(self, report, rc="0", known=""):
        with tempfile.NamedTemporaryFile("w", delete=False) as f:
            f.write(report)
        try:
            return self.bash(self.fn("ph3_snapshot_level") + 'ph3_snapshot_level "$1" "$2" "$3"', f.name, rc, known).stdout.strip()
        finally:
            os.unlink(f.name)

    def clean(self, extra=""):
        lines = ["# Antumbra PH3 snapshot (MOD10, report format 1)"]
        for n in self.SECTIONS:
            lines += ["## " + n, "  inet6 [IPv6 global /64] scope global", "-j MARK --set-xmark 0x1000000/0x1000000",
                      "tcp dpts:32768:60999 udp dpt:5060 netId 101 uid 10123 user 10 app 10150 up 0 d 3 h 25 min",
                      "IMS: cell [IPv6 any /0] at 10:00:00 12345 1234K id: -1 phone 0: 1 package (system 0; unknown 0)",
                      "callback mode: off; nf_log/2 reads NONE; mnc[redacted].mcc[redacted]; the phone process's dump: read"]
        return "\n".join(lines + [extra, "# end of report", ""])

    def test_the_report_is_judged_on_the_host_too(self):
        self.assertEqual(self.level(self.clean()), "ok")
        self.assertEqual(self.level(self.clean(), rc="1"), "warn the kit exited with 1")
        self.assertEqual(self.level(self.clean().replace("## NFLOG\n", "")), "warn not every section")
        self.assertEqual(self.level(self.clean().replace("# end of report", "")), "warn no end of report")
        for extra, why in (("inet 10.0.2.15/24", "an IPv4 address"), ("2001:db8::1", "an IPv6 address"),
                           ("fe80::5054:ff:fe12:3456", "an IPv6 address"), ("::1", "an IPv6 address"),
                           ("02-15-b2-00-00-00", "a MAC address"), ("02:15:b2:00:00:00", "a MAC address"),
                           ("2001:0db8:85a3:0000:0000:8a2e:0370:7334", "an IPv6 address"), ("[a::b]:443", "an IPv6 address"),
                           ("hwaddr aabb.ccdd.eeff", "a MAC address"),
                           ("imei 490154203237518", "a long number"), ("+0987654321", "a long number"),
                           ("+1 555-123-4567", "a number in groups"), ("(555) 123-4567", "a number in groups"),
                           ("imei 35-209900-176148-1", "a number in groups"),
                           ("ims.mnc260.mcc310.3gppnetwork.org", "an MCC or MNC;a package name"),
                           ("packages [org.example.simapp]", "a package name")):
            self.assertEqual(self.level(self.clean(extra)), "warn " + why, extra)
        self.assertEqual(self.level(self.clean("network AndroidWifi"), known="10.0.2.15 AndroidWifi"),
                         "warn one of the device's own addresses or names")
        # The reason names the kind, never the value.
        self.assertNotIn("10.0.2.15", self.level(self.clean("10.0.2.15"), known="10.0.2.15"))
        self.assertEqual(self.level(self.clean("10.0.2.15 02:15:b2:00:00:00"), rc="3"),
                         "warn the kit exited with 3;an IPv4 address;a MAC address")
        # A real IPv6 match: no time, port range or MAC address reads as one.
        for text in ("10:00:00", "dpts:32768:60999", "02:15:b2:00:00:00", "phone 0: ims", "e::x", "::"):
            self.assertNotIn("an IPv6 address", self.level(self.clean(text)), text)
        for text in ("::1", "fe80::1", "64:ff9b::1", "2001:db8:1:2:3:4:5:6", "x 2001:db8:: y"):
            self.assertEqual(self.level(self.clean(text)), "warn an IPv6 address", text)


class LawnchairPrefsTest(unittest.TestCase):
    """ui/lawnchair-prefs.sh: Lawnchair's first Preferences DataStore file."""

    SCRIPT = os.path.join(os.path.dirname(CI), "ui", "lawnchair-prefs.sh")

    @staticmethod
    def _fields(b):
        out, i = [], 0
        while i < len(b):
            def varint():
                nonlocal i
                v = s = 0
                while True:
                    x = b[i]
                    i += 1
                    v |= (x & 0x7F) << s
                    s += 7
                    if x < 0x80:
                        return v
            tag = varint()
            if tag & 7 == 0:
                out.append((tag >> 3, varint()))
            else:
                n = varint()
                out.append((tag >> 3, b[i:i + n]))
                i += n
        return out

    def _run(self, root, pkg="p"):
        env = dict(os.environ, ANTUMBRA_APP_DATA=root)
        return subprocess.run(["sh", self.SCRIPT, pkg], env=env, capture_output=True, text=True)

    def test_writes_both_files_once(self):
        with tempfile.TemporaryDirectory() as root:
            os.mkdir(os.path.join(root, "p"))
            r = self._run(root)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            path = os.path.join(root, "p", "files", "datastore", "preferences.preferences_pb")
            with open(path, "rb") as f:
                data = f.read()
            prefs = {}
            for field, entry in self._fields(data):
                self.assertEqual(field, 1)
                e = dict(self._fields(entry))
                prefs[e[1].decode()] = dict(self._fields(e[2]))
            self.assertEqual(prefs, {"hotseat_mode": {5: b"disabled"},
                                     "enable_smartspace": {1: 0}, "enable_feed": {1: 0},
                                     "drawer_columns": {3: 5},
                                     "search_algorithm": {5: b"appSearch"}})
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            xmlf = os.path.join(root, "p", "shared_prefs", "com.android.launcher3.prefs.xml")
            m = ET.parse(xmlf).getroot()
            got = {e.get("name"): (e.tag, e.get("value", e.text)) for e in m}
            self.assertEqual(got, {
                "pref_workspaceColumns": ("int", "5"), "pref_hotseatColumns": ("int", "5"),
                "themed_icons": ("boolean", "true"), "drawer_themed_icons": ("boolean", "true"),
                "pref_themedIconPackPackage": ("string", "app.lawnchair.lawnicons"),
                "pref_searchResultStartPageSuggestion": ("boolean", "false")})
            self.assertEqual(os.stat(xmlf).st_mode & 0o777, 0o660)
            for d in ("files", "shared_prefs"):
                self.assertEqual(os.stat(os.path.join(root, "p", d)).st_mode & 0o777, 0o771)
            self.assertEqual(os.listdir(os.path.dirname(xmlf)), ["com.android.launcher3.prefs.xml"])
            # Lawnchair's own file is never overwritten.
            with open(path, "wb") as f:
                f.write(b"owner")
            r = self._run(root)
            self.assertEqual(r.returncode, 0)
            self.assertEqual(r.stdout.count("left as it is"), 2, r.stdout)
            with open(path, "rb") as f:
                self.assertEqual(f.read(), b"owner")

    def test_not_installed(self):
        with tempfile.TemporaryDirectory() as root:
            r = self._run(root, "absent")
            self.assertEqual(r.returncode, 1)
            self.assertIn("not installed for user 0", r.stdout)

    def test_bad_user(self):
        with tempfile.TemporaryDirectory() as root:
            env = dict(os.environ, ANTUMBRA_APP_DATA=root)
            r = subprocess.run(["sh", self.SCRIPT, "p", "1;x"], env=env, capture_output=True, text=True)
            self.assertEqual(r.returncode, 2)
            self.assertIn("bad user", r.stdout)


class FetchLauncherTest(unittest.TestCase):
    """ui/fetch-launcher.sh: an APK is kept only with the pinned SHA-256 and signer."""

    SCRIPT = os.path.join(os.path.dirname(CI), "ui", "fetch-launcher.sh")

    def _run(self, d, sha, cert):
        apk = os.path.join(d, "a.apk")
        with open(apk, "wb") as f:
            f.write(b"apk")
        signer = os.path.join(d, "apksigner")
        with open(signer, "w") as f:
            f.write("#!/bin/sh\necho 'Signer #1 certificate SHA-256 digest: AB12'\n")
        os.chmod(signer, 0o755)
        lst = os.path.join(d, "list.txt")
        with open(lst, "w") as f:
            f.write("# comment\n\napp.x\t1\tfile://%s\t%s\t%s\n" % (apk, sha, cert))
        out = os.path.join(d, "out")
        r = subprocess.run(["sh", self.SCRIPT, "--out", out, "--list", lst, "--apksigner", signer],
                           capture_output=True, text=True)
        return r, os.path.join(out, "app.x.apk")

    def test_pinned(self):
        good = hashlib.sha256(b"apk").hexdigest()
        with tempfile.TemporaryDirectory() as d:
            r, got = self._run(d, good, "ab12")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue(os.path.isfile(got))
        with tempfile.TemporaryDirectory() as d:
            r, got = self._run(d, "0" * 64, "ab12")
            self.assertEqual(r.returncode, 1)
            self.assertIn("not the pinned", r.stderr)
            self.assertFalse(os.path.exists(got))
        with tempfile.TemporaryDirectory() as d:
            r, got = self._run(d, good, "cd34")
            self.assertEqual(r.returncode, 1)
            self.assertIn("signer ab12", r.stderr)
            self.assertFalse(os.path.exists(got))


class LauncherListTest(unittest.TestCase):
    """ui/launcher.txt: what the module puts in as system apps."""

    LIST = os.path.join(os.path.dirname(CI), "ui", "launcher.txt")
    BUILD = os.path.join(os.path.dirname(CI), "module", "build-module.sh")

    def _rows(self):
        with open(self.LIST) as f:
            return [ln.rstrip("\n").split("\t") for ln in f if ln.strip() and not ln.startswith("#")]

    def test_rows_are_pinned(self):
        for row in self._rows():
            self.assertEqual(len(row), 5, row)
            pkg, _version, url, sha, signer = row
            self.assertTrue(url.startswith("https://"), url)
            self.assertRegex(sha, r"^[0-9a-f]{64}$")
            self.assertRegex(signer, r"^[0-9a-f]{64}$")

    def test_fdroid_is_fdroids_own(self):
        import applab
        rows = {r[0]: r for r in self._rows()}
        self.assertIn("org.fdroid.fdroid", rows)
        self.assertEqual(rows["org.fdroid.fdroid"][4], applab.FDROID_SIGNER)
        self.assertTrue(rows["org.fdroid.fdroid"][2].startswith(applab.FDROID_REPO + "/"))

    def test_no_proprietary_store_in_the_module(self):
        pkgs = {r[0] for r in self._rows()}
        self.assertFalse(pkgs & {"cm.aptoide.pt", "com.taptap.global"})

    def test_build_puts_in_every_row_never_privileged(self):
        with open(self.BUILD) as f:
            build = f.read()
        apps = re.search(r"^LAUNCHER_APPS='([^']*)'", build, re.M).group(1).split()
        self.assertEqual({a.split(":")[0] for a in apps}, {r[0] for r in self._rows()})
        self.assertNotIn("priv-app", re.sub(r"(?m)^\s*#.*$", "", build))

    def test_the_app_lab_reads_whether_the_tor_widget_is_bound(self):
        apps = read(os.path.join(CI, "emulator-apps.sh"))
        fn = apps[apps.index("widget_bound() {"):]
        fn = fn[:fn.index("\n}\n") + 3]
        # The grant is the module's (launcher_bind), never `cmd appwidget`.
        self.assertIn("app_process /system/bin org.antumbra.welcome.BindGrant app.lawnchair 0", apps)
        self.assertNotIn("grantbind", apps)
        with tempfile.TemporaryDirectory() as d:
            def bound(text):
                f = os.path.join(d, "dump.txt")
                with open(f, "w") as out:
                    out.write(text)
                return subprocess.run(["bash", "-c", fn + 'widget_bound "$1"', "-", f]).returncode == 0
            cmp = "ComponentInfo{org.antumbra.welcome/org.antumbra.welcome.TorWidget}"
            self.assertTrue(bound("AppWidgetIds:\n  [0] id=1\n    provider=ProviderId{user:0, app:10123, cmp:%s}\n" % cmp))
            self.assertTrue(bound("    provider=ProviderId{user:0, cmp:ComponentInfo{org.antumbra.welcome/.TorWidget}}\n"))
            self.assertFalse(bound("Providers:\n  [0] provider ProviderId{user:0, cmp:%s}\nAppWidgetIds:\n  [0] id=1\n    provider=null\n" % cmp))
            self.assertFalse(bound(""))


if __name__ == "__main__":
    unittest.main()

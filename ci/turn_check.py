#!/usr/bin/env python3
"""TURN checks against coturn with the credentials Tuwunel hands out.

    turn_check.py <host> <username> <password> [--cafile CA]

Per transport (UDP 3478, TCP 3478, TLS 5349): an authenticated Allocate must
succeed and a wrong password must be refused. Unauthenticated STUN Binding must
get no success answer (no-stun), and TURNS must refuse TLS 1.2.
Exit status = number of failed checks. Standard library only.
"""
import argparse
import hashlib
import hmac
import os
import socket
import ssl
import struct
import sys
import zlib

MAGIC = 0x2112A442
BINDING, ALLOCATE = 0x0001, 0x0003
SUCCESS, ERROR = 0x0100, 0x0110
A_USERNAME, A_INTEGRITY, A_ERROR, A_REALM, A_NONCE = 0x0006, 0x0008, 0x0009, 0x0014, 0x0015
A_TRANSPORT, A_RELAYED, A_FINGERPRINT = 0x0019, 0x0016, 0x8028


def attr(kind, value):
    pad = (4 - len(value) % 4) % 4
    return struct.pack("!HH", kind, len(value)) + value + b"\0" * pad


def message(method, attrs, key=None):
    tid = os.urandom(12)
    body = b"".join(attrs)
    if key is not None:  # MESSAGE-INTEGRITY covers the header with the length including itself
        head = struct.pack("!HHI", method, len(body) + 24, MAGIC) + tid
        body += attr(A_INTEGRITY, hmac.new(key, head + body, hashlib.sha1).digest())
    head = struct.pack("!HHI", method, len(body) + 8, MAGIC) + tid
    crc = (zlib.crc32(head + body) ^ 0x5354554E) & 0xFFFFFFFF
    body += attr(A_FINGERPRINT, struct.pack("!I", crc))
    return struct.pack("!HHI", method, len(body), MAGIC) + tid + body


def parse(data):
    kind, length = struct.unpack("!HH", data[:4])
    attrs, pos = {}, 20
    while pos < 20 + length:
        t, n = struct.unpack("!HH", data[pos:pos + 4])
        attrs[t] = data[pos + 4:pos + 4 + n]
        pos += 4 + n + (4 - n % 4) % 4
    return kind, attrs


class Conn:
    def __init__(self, host, transport, cafile):
        self.udp = transport == "udp"
        if self.udp:
            self.s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.s.connect((host, 3478))
        else:
            port = 5349 if transport == "tls" else 3478
            self.s = socket.create_connection((host, port), timeout=5)
            if transport == "tls":
                ctx = ssl.create_default_context(cafile=cafile)
                self.s = ctx.wrap_socket(self.s, server_hostname=host)
        self.s.settimeout(3)

    def ask(self, msg):
        self.s.sendall(msg) if not self.udp else self.s.send(msg)
        if self.udp:
            return parse(self.s.recv(2048))
        head = self._read(20)
        return parse(head + self._read(struct.unpack("!H", head[2:4])[0]))

    def _read(self, n):
        buf = b""
        while len(buf) < n:
            chunk = self.s.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("closed")
            buf += chunk
        return buf


def allocate(host, transport, user, password, cafile):
    """Returns (ok, detail)."""
    c = Conn(host, transport, cafile)
    want_udp = attr(A_TRANSPORT, bytes([17, 0, 0, 0]))
    kind, a = c.ask(message(ALLOCATE, [want_udp]))
    if kind != ALLOCATE | ERROR or A_NONCE not in a:
        return False, f"no 401 challenge (type {kind:#06x})"
    realm, nonce = a[A_REALM], a[A_NONCE]
    key = hashlib.md5(user.encode() + b":" + realm + b":" + password.encode()).digest()
    kind, a = c.ask(message(ALLOCATE, [want_udp, attr(A_USERNAME, user.encode()),
                                       attr(A_REALM, realm), attr(A_NONCE, nonce)], key))
    if kind == ALLOCATE | SUCCESS and A_RELAYED in a:
        return True, f"relay allocated (realm {realm.decode()})"
    code = a.get(A_ERROR, b"\0\0\0\0")
    return False, f"error {code[2] * 100 + code[3]} {code[4:].decode(errors='replace')}"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("host")
    p.add_argument("username")
    p.add_argument("password")
    p.add_argument("--cafile")
    args = p.parse_args()
    fails = 0

    def report(ok, what):
        nonlocal fails
        print(("ok   - " if ok else "FAIL - ") + what)
        fails += not ok

    for transport in ("udp", "tcp", "tls"):
        try:
            ok, detail = allocate(args.host, transport, args.username, args.password, args.cafile)
        except Exception as e:  # noqa: BLE001 - any failure is a failed check
            ok, detail = False, repr(e)
        report(ok, f"TURN allocate over {transport}: {detail}")
        try:
            ok, detail = allocate(args.host, transport, args.username, args.password + "x", args.cafile)
            report(not ok, f"TURN wrong password refused over {transport}: {detail}")
        except Exception as e:  # noqa: BLE001
            report(False, f"TURN wrong password over {transport}: {e!r}")

    try:  # no-stun: coturn must not answer unauthenticated Binding requests
        kind, _ = Conn(args.host, "udp", None).ask(message(BINDING, []))
        report(kind != BINDING | SUCCESS, f"unauthenticated STUN binding not served (answer {kind:#06x})")
    except (socket.timeout, ConnectionError, OSError):
        report(True, "unauthenticated STUN binding not served (no answer)")

    try:
        ctx = ssl.create_default_context(cafile=args.cafile)
        ctx.maximum_version = ssl.TLSVersion.TLSv1_2
        with ctx.wrap_socket(socket.create_connection((args.host, 5349), timeout=5),
                             server_hostname=args.host):
            report(False, "TURNS refuses TLS 1.2 (handshake succeeded)")
    except ssl.SSLError as e:
        report(True, f"TURNS refuses TLS 1.2 ({e.reason})")

    sys.exit(fails)


if __name__ == "__main__":
    main()

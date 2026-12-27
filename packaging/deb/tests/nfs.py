#!/usr/bin/env python3
"""Exercise an unfsd over NFSv3 as Linux's client does, without mounting.

Usage: nfs.py UNFSD [LISTEN_ADDR]

Checks that it serves a directory, and that an UNCHECKED CREATE of an existing
file (Linux 6.12+ sends one for `>>`) leaves its contents alone unless the client
asks for size 0. A stock unfsd truncates the file.
"""
import os
import socket
import struct
import subprocess
import sys
import tempfile
import time

NFS, MOUNT = 100003, 100005


def opaque(b):
    return struct.pack(">I", len(b)) + b + b"\0" * (-len(b) % 4)


class Reply:
    def __init__(self, data):
        self.data, self.at = data, 0

    def u32(self):
        (v,) = struct.unpack_from(">I", self.data, self.at)
        self.at += 4
        return v

    def opaque(self):
        n = self.u32()
        v = self.data[self.at : self.at + n]
        self.at += n + -n % 4
        return v


def call(sock, prog, proc, body):
    auth = struct.pack(">II", 0, 0)  # AUTH_NONE
    cred = struct.pack(">I", 0) + opaque(b"test") + struct.pack(">III", os.getuid(), os.getgid(), 0)
    msg = struct.pack(">6I", 7, 0, 2, prog, 3, proc) + struct.pack(">I", 1) + opaque(cred) + auth + body
    sock.sendall(struct.pack(">I", 0x80000000 | len(msg)) + msg)
    data, last = b"", False
    while not last:
        (head,) = struct.unpack(">I", recv(sock, 4))
        last = bool(head & 0x80000000)
        data += recv(sock, head & 0x7FFFFFFF)
    r = Reply(data)
    assert (r.u32(), r.u32(), r.u32()) == (7, 1, 0), "call not accepted"
    r.u32(), r.opaque()  # verifier
    assert r.u32() == 0, "call failed"
    return r


def recv(sock, n):
    out = b""
    while len(out) < n:
        part = sock.recv(n - len(out))
        assert part, "server closed the connection"
        out += part
    return out


def main():
    unfsd = os.path.abspath(sys.argv[1])
    addr = sys.argv[2] if len(sys.argv) > 2 else "127.0.0.1"
    with tempfile.TemporaryDirectory() as tmp:
        share = os.path.join(tmp, "my share")
        os.mkdir(share)
        path = os.path.join(share, "file")
        with open(path, "w") as f:
            f.write("one\n")
        exports = os.path.join(tmp, "exports")
        with open(exports, "w") as f:
            f.write(f'"{share}" {addr}(rw,no_root_squash,insecure)\n')
        with socket.socket() as s:
            s.bind((addr, 0))
            port = s.getsockname()[1]
        # The options wslc uses (src/nfs.rs).
        args = ["-s", "-p", "-t", "-d", "-l", addr, "-n", str(port), "-m", str(port), "-e", exports]
        server = subprocess.Popen([unfsd, *args], stdout=subprocess.DEVNULL)
        try:
            for _ in range(50):
                try:
                    sock = socket.create_connection((addr, port), 5)
                    break
                except ConnectionRefusedError:
                    time.sleep(0.1)
            else:
                sys.exit("unfsd did not start listening")
            r = call(sock, MOUNT, 1, opaque(share.encode()))
            assert r.u32() == 0, "MNT refused"
            root = r.opaque()

            def create(size):
                # sattr3: only size is ever set.
                sattr = struct.pack(">III", 0, 0, 0)
                sattr += struct.pack(">I", 0) if size is None else struct.pack(">IQ", 1, size)
                sattr += struct.pack(">II", 0, 0)
                body = opaque(root) + opaque(b"file") + struct.pack(">I", 0) + sattr
                assert call(sock, NFS, 8, body).u32() == 0, "CREATE failed"
                with open(path) as f:
                    return f.read()

            assert create(None) == "one\n", "CREATE without a size truncated an existing file"
            assert create(0) == "", "CREATE with size 0 did not truncate"
        finally:
            server.kill()
            server.wait()
    print(f"unfsd serves {addr} and keeps existing files")


main()

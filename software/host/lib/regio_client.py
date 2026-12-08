#!/usr/bin/env python3
"""TCP register client for the mbf_serial_nco FPGA.

Connects to regio_server.py (running where the FTDI UART is, e.g. the
Raspberry Pi) and exposes the same non-interactive register CLI as
regio_cli.py, but over the network.  Mirrors regio_cli's interface:

  1. One-shot CLI (one transaction per process):
        regio_client.py read  0x08            -> prints  0x00000003
        regio_client.py write 0x08 0x3        -> prints nothing, exits 0

  2. Batch over stdin (piped commands, one per line).  One output line per
     command: read -> 0x00000003, write -> OK, version -> <server VERSION>,
     failure -> ERR <message>.

The real register access lives in regio_lib.py; regio_server.py performs it
over UART.  `--version` connects to the server and reports the SERVER's
version (the deployed Pi core version).
"""

import argparse
import os
import socket
import sys

# The shared register-access core is software/common/regio_lib.py.  Resolve it
# from the repo checkout (sibling ../common) or from wherever regio_lib.py sits.
_HERE = os.path.dirname(os.path.abspath(__file__))
# regio_lib lives in software/common (two levels up from lib/).
for _p in (os.path.join(_HERE, "..", "..", "common"), _HERE):
    if os.path.isfile(os.path.join(_p, "regio_lib.py")):
        sys.path.insert(0, _p)
        break

from regio_lib import run_batch, parse_addr, parse_value, format_value
from host_config import default_host


class TcpClient:
    """Line-based TCP client to regio_server; same interface as RegClient.

    .read/.write/.version send a text command line and interpret the server's
    one-line response, so regio_lib's dispatch/run_batch work unchanged.
    """

    def __init__(self, host, port, timeout=5.0):
        self._sock = socket.create_connection((host, port), timeout=timeout)
        self._sock.settimeout(timeout)
        self._rfile = self._sock.makefile("rb")
        self._wfile = self._sock.makefile("wb")

    def _request(self, line):
        self._wfile.write((line + "\n").encode("utf-8"))
        self._wfile.flush()
        resp = self._rfile.readline()
        if not resp:
            raise RuntimeError("server closed the connection")
        text = resp.decode("utf-8", "replace").strip()
        if text.startswith("ERR"):
            raise RuntimeError(text[4:].strip())
        return text

    def read(self, address):
        addr = address & 0xFFFF
        text = self._request(f"read 0x{addr:04x}")
        try:
            return int(text, 16)
        except ValueError:
            raise RuntimeError(f"unexpected reply to read 0x{addr:04x}: {text!r}")

    def write(self, address, value):
        addr = address & 0xFFFF
        text = self._request(f"write 0x{addr:04x} 0x{value & 0xFFFFFFFF:08x}")
        if text != "OK":
            raise RuntimeError(f"unexpected reply to write 0x{addr:04x}: {text!r}")

    def version(self):
        return self._request("version")

    def close(self):
        try:
            self._wfile.close()
        except Exception:
            pass
        try:
            self._rfile.close()
        except Exception:
            pass
        self._sock.close()


def build_arg_parser():
    p = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default=default_host(),
                   help="server host (default from config.yml rpi_host at the repo root)")
    p.add_argument("--port", type=int, default=4000,
                   help="server TCP port (default: 4000)")
    p.add_argument("--timeout", type=float, default=5.0,
                   help="connection/response timeout in seconds (default: 5.0)")
    p.add_argument("--version", action="store_true",
                   help="query and print the SERVER's version, then exit")
    sub = p.add_subparsers(dest="cmd")

    pr = sub.add_parser("read", help="read a register (byte address) and print its value")
    pr.add_argument("addr", help="register byte address, e.g. 0x08 or 8")

    pw = sub.add_parser("write", help="write a register (byte address)")
    pw.add_argument("addr", help="register byte address, e.g. 0x08 or 8")
    pw.add_argument("value", help="32-bit value to write, e.g. 0x3 or 3")
    return p


def main(argv=None):
    args = build_arg_parser().parse_args(argv)
    client = TcpClient(args.host, args.port, args.timeout)
    try:
        if args.version:
            print(client.version())
            return 0
        if args.cmd == "read":
            print(format_value(client.read(parse_addr(args.addr))))
            return 0
        if args.cmd == "write":
            client.write(parse_addr(args.addr), parse_value(args.value))
            return 0
        # No subcommand: batch over stdin.
        return run_batch(client, sys.stdin)
    finally:
        client.close()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception as exc:  # connection/reply errors -> stderr, exit non-zero
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(1)

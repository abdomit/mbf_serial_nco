#!/usr/bin/env python3
"""Minimal, register-map-agnostic UART register CLI for the mbf_serial_nco FPGA.

A thin wrapper over regio_lib: it connects to the FPGA over the FTDI UART (the
real register access is in regio_lib.py) and exposes a script-friendly,
non-interactive interface.  No REPL.  This is the tool meant to be installed
once on the Raspberry Pi and driven by other scripts.

  1. One-shot CLI (one transaction per process):
        regio_cli.py read  0x08            -> prints  0x00000003
        regio_cli.py write 0x08 0x3        -> prints nothing, exits 0

  2. Batch over stdin (many transactions, one process): piped commands, one per
     line ('read ADDR' / 'write ADDR VALUE' / 'version').  One output line per
     command: read -> 0x00000003, write -> OK, version -> <VERSION>,
     failure -> ERR <message>.

Errors go to stderr (single-shot) or as ERR lines / non-zero exit (batch).

Requires pyserial: pip install pyserial
"""

import argparse
import os
import sys

# The shared register-access core is software/common/regio_lib.py.  Resolve it
# whether we run from the repo checkout (sibling ../common) or from a flat copy
# deployed onto the Raspberry Pi (regio_lib.py placed next to this tool).
_HERE = os.path.dirname(os.path.abspath(__file__))
for _p in (os.path.join(_HERE, "..", "common"), _HERE):
    if os.path.isfile(os.path.join(_p, "regio_lib.py")):
        sys.path.insert(0, _p)
        break

from regio_lib import (
    RegClient, run_batch, parse_addr, parse_value, format_value,
    VERSION, DEFAULT_PORT, DEFAULT_BAUD, DEFAULT_TIMEOUT,
)


def build_arg_parser():
    p = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--version", action="version", version=VERSION,
                   help="print the tool version and exit")
    p.add_argument("-p", "--port", default=os.environ.get("REG_IO_PORT", DEFAULT_PORT),
                   help=f"UART device (default: {DEFAULT_PORT})")
    p.add_argument("-b", "--baud", type=int, default=DEFAULT_BAUD,
                   help=f"baud rate (default: {DEFAULT_BAUD})")
    p.add_argument("-t", "--timeout", type=float, default=DEFAULT_TIMEOUT,
                   help=f"serial timeout in seconds (default: {DEFAULT_TIMEOUT})")
    sub = p.add_subparsers(dest="cmd")

    pr = sub.add_parser("read", help="read a register (byte address) and print its value")
    pr.add_argument("addr", help="register byte address, e.g. 0x08 or 8")

    pw = sub.add_parser("write", help="write a register (byte address)")
    pw.add_argument("addr", help="register byte address, e.g. 0x08 or 8")
    pw.add_argument("value", help="32-bit value to write, e.g. 0x3 or 3")
    return p


def main(argv=None):
    args = build_arg_parser().parse_args(argv)
    client = RegClient(args.port, args.baud, args.timeout)
    try:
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
    except Exception as exc:  # runtime/serial errors -> stderr, exit non-zero
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(1)

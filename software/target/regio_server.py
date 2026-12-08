#!/usr/bin/env python3
"""TCP service for the mbf_serial_nco register interface.

Runs on the machine that owns the FTDI UART (e.g. the Raspberry Pi) and lets
remote scripts read/write registers over the network instead of over SSH-per
call.  It wraps regio_lib.RegClient for the actual UART transaction and speaks
a simple line-based protocol (mirroring regio_cli's batch mode):

    read ADDR         -> 0x00000003
    write ADDR VALUE  -> OK
    version           -> <VERSION>
    bad / failure     -> ERR <message>

One client is served at a time (single sequential); a per-connection idle
timeout stops a stalled client from holding the single UART forever.

Usage:
    regio_server.py [--bind 0.0.0.0] [--port 4000] [--uart /dev/ttyUSB1]
                    [--baud 115200] [--timeout 1.0] [--idle 30] [--verbose]
"""

import argparse
import os
import signal
import socket
import socketserver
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
    RegClient, handle_command, VERSION, DEFAULT_PORT, DEFAULT_BAUD,
    DEFAULT_TIMEOUT,
)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(self.server.idle_timeout)
        if self.server.verbose:
            print(f"regio_server: + connection from "
                  f"{self.client_address[0]}:{self.client_address[1]}", flush=True)
        while True:
            try:
                line = self.rfile.readline()
            except socket.timeout:
                break                 # idle connection
            except OSError:
                break
            if not line:
                break                 # client closed the connection
            result = handle_command(self.server.client,
                                    line.decode("utf-8", "replace"))
            if result is None:
                continue
            self.wfile.write((result + "\n").encode("utf-8"))
            self.wfile.flush()
        if self.server.verbose:
            print(f"regio_server: - connection closed from "
                  f"{self.client_address[0]}:{self.client_address[1]}", flush=True)


class RegioServer(socketserver.TCPServer):
    allow_reuse_address = True

    def __init__(self, addr, client, idle_timeout, verbose=False):
        self.client = client
        self.idle_timeout = idle_timeout
        self.verbose = verbose
        super().__init__(addr, Handler)


def build_arg_parser():
    p = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--version", action="version", version=VERSION,
                   help="print the tool version and exit")
    p.add_argument("--bind", default="0.0.0.0",
                   help="TCP bind address (default: 0.0.0.0)")
    p.add_argument("--port", type=int, default=4000,
                   help="TCP port (default: 4000)")
    p.add_argument("--uart", default=DEFAULT_PORT,
                   help=f"UART device (default: {DEFAULT_PORT})")
    p.add_argument("--baud", type=int, default=DEFAULT_BAUD,
                   help=f"baud rate (default: {DEFAULT_BAUD})")
    p.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT,
                   help=f"serial timeout in seconds (default: {DEFAULT_TIMEOUT})")
    p.add_argument("--idle", type=float, default=30.0,
                   help="per-connection idle timeout in seconds (default: 30.0)")
    p.add_argument("--verbose", action="store_true",
                   help="log a line for every new connection (and its close)")
    return p


def main(argv=None):
    args = build_arg_parser().parse_args(argv)
    client = RegClient(args.uart, args.baud, args.timeout)
    server = RegioServer((args.bind, args.port), client, args.idle, args.verbose)

    def _sigterm(_signum, _frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _sigterm)
    print(f"regio_server {VERSION} listening on {args.bind}:{args.port} "
          f"(uart={args.uart})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:          # Ctrl+C
        print("shutting down", file=sys.stderr)
    except SystemExit:                 # SIGTERM
        pass
    finally:
        server.server_close()
        client.close()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(1)

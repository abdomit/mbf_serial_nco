#!/usr/bin/env python3
"""Stream a bitstream to the mbf_serial_nco FPGA over TCP.

Connects to the Raspberry Pi's fpgaprog socat listener
(software/target/fpga_prog_server.sh, default port 4001), which programs the KC705
(XC7K325T-2FFG900C) into SRAM via openFPGALoader.  Sends the
whole .bit file, half-closes to signal
end-of-file, then relays back anything the server sends (openFPGALoader stdout).

Stdlib only (socket); this is the client invoked by program_fpga.sh, so the
build host needs no socat install.
"""

import argparse
import socket
import sys

from host_config import default_host

CHUNK = 65536
DEFAULT_IDLE = 120.0    # max wait for the server to close after the file


def send_bitstream(bit, host, port, idle=DEFAULT_IDLE):
    """Stream `bit` to host:port; print server's relayed output; return rc."""
    try:
        with open(bit, "rb") as f:
            size = 0
            for block in iter(lambda: f.read(CHUNK), b""):
                size += len(block)
    except OSError as exc:
        print(f"error: cannot read bitstream {bit!r}: {exc}", file=sys.stderr)
        return 1

    try:
        sock = socket.create_connection((host, port), timeout=10)
    except OSError as exc:
        print(f"error: cannot connect to {host}:{port}: {exc}", file=sys.stderr)
        return 1

    try:
        with open(bit, "rb") as f:
            while True:
                block = f.read(CHUNK)
                if not block:
                    break
                sock.sendall(block)

        try:
            sock.shutdown(socket.SHUT_WR)   # signal end-of-file to openFPGALoader
        except OSError:
            pass

        sock.settimeout(idle)
        out = bytearray()
        try:
            while True:
                chunk = sock.recv(CHUNK)
                if not chunk:               # server closed the connection
                    break
                out += chunk
        except socket.timeout:
            print(f"error: timed out waiting for server close after {idle}s",
                  file=sys.stderr)
            return 1
        except OSError as exc:
            if exc.errno not in (107, 104):  # ENOTCONN / ECONNRESET
                raise

        text = out.decode("utf-8", "replace").strip()
        if not text:
            return 0
        # The server-side helper appends a terminal sentinel line that carries
        # the REAL openFPGALoader result (the bare socket close was previously
        # taken for success even when programming failed).
        lines = [ln for ln in text.splitlines() if ln.strip()]
        last = lines[-1] if lines else ""
        if last in ("__PROGRAM_OK__", "__PROGRAM_FAIL__"):
            display = "\n".join(lines[:-1]) if lines[:-1] else ""
            if display:
                print(display)
            return 0 if last == "__PROGRAM_OK__" else 1
        print(text)
        return 0
    finally:
        sock.close()


def main(argv=None):
    p = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("bit", help="path to the .bit bitstream file")
    p.add_argument("--host", default=default_host(),
                   help="server host (default from config.yml rpi_host at the repo root)")
    p.add_argument("--port", type=int, default=4001,
                   help="server TCP port (default: 4001)")
    p.add_argument("--idle", type=float, default=DEFAULT_IDLE,
                   help="seconds to wait for the server to close (default: 120)")
    args = p.parse_args(argv)
    return send_bitstream(args.bit, args.host, args.port, args.idle)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(1)

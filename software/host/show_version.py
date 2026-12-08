#!/usr/bin/env python3
"""Show the FPGA design version and the commit it was built from.

Reads the mbf_serial_nco_sys identity registers and prints the design VERSION
(major.minor.patch) and the source commit SHA (GIT_REV, lowercase hex), with a
'-dirty' suffix when bit0 of GIT_DIRTY (the worktree had uncommitted changes when
the bitstream was built) is set:

    Version     : 1.0.0
    Commit      : a87a8ff
    Commit      : a87a8ff-dirty

GIT_REV stores the short commit SHA as an unsigned 32-bit integer (the hex
abbreviation interpreted as its value), so a leading '0' digit of the
abbreviation is not preserved (e.g. 0abc123 -> abc123); the value still
identifies the commit.

Talks over TCP to the regio_server on the Pi (default host from config.yml
rpi_host, port 4000) or directly over the USB UART (--transport serial).
"""

import argparse
import os
import sys

# mbf_serial_nco_client (same directory) and host_config (sibling lib/) on the path.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))

import mbf_serial_nco_client as tlc        # noqa: E402


def _row(label, value):
    """Aligned label/value line."""
    return f"{label:<13}: {value}"


def main(argv=None):
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    # Connection / default register interface (TCP -> regio_server on the Pi).
    p.add_argument("--timeout", type=float, default=5.0,
                   help="connection/read timeout (default: 5.0)")
    p.add_argument("--transport", choices=("tcp", "serial"), default="tcp",
                   help="register-access transport (default: tcp)")
    p.add_argument("--host", default=tlc.default_host(),
                   help="regio_server host for the TCP transport (default from config.yml rpi_host)")
    p.add_argument("--port", type=int, default=4000,
                   help="regio_server TCP port (default: 4000)")
    p.add_argument("--uart", default="/dev/ttyUSB1",
                   help="UART device for the serial transport (default: /dev/ttyUSB1)")
    p.add_argument("--baud", type=int, default=115200,
                   help="baud rate for the serial transport (default: 115200)")

    args = p.parse_args(argv)

    client = tlc.make_client(args)
    try:
        ver = int(client.read(tlc.REGS["MBF_SERIAL_NCO_SYS_REGS_VERSION"]))
        git_rev = int(client.read(tlc.REGS["MBF_SERIAL_NCO_SYS_REGS_GIT_REV"]))
        git_flags = int(client.read(tlc.REGS["MBF_SERIAL_NCO_SYS_REGS_GIT_DIRTY"]))
    finally:
        client.close()

    # VERSION packs major.minor.patch in the low 24 bits (0x00010000 -> 1.0.0):
    # major = bits 23:16, minor = 15:8, patch = 7:0.
    major = (ver >> 16) & 0xFF
    minor = (ver >> 8) & 0xFF
    patch = ver & 0xFF
    version = f"{major}.{minor}.{patch}"

    # GIT_REV is the short SHA as a number (render as lowercase hex); GIT_DIRTY
    # bit0 = the worktree was dirty when the bitstream was built.
    sha = f"{git_rev:x}"
    dirty = (git_flags & 0x1) != 0
    commit = f"{sha}-dirty" if dirty else sha

    print(_row("Version", version))
    print(_row("Commit", commit))
    return 0


if __name__ == "__main__":
    sys.exit(main())
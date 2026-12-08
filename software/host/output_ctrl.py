#!/usr/bin/env python3
"""Set the amplitude and frequency offset of the DAC output.

Examples:
    output_ctrl.py amplitude 0.5    # amplitude at half full scale
    output_ctrl.py offset 4         # apply a frequency offset
"""

import argparse
import os
import sys

# mbf_serial_nco_client (same directory) and host_config / dac_math (sibling lib/)
# on the path.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))

import mbf_serial_nco_client as tlc  # noqa: E402
from dac_math import (assemble48, seed_to_rel, rel_to_seed,  # noqa: E402
                      code_to_norm, norm_to_code)


def _client(args):
    return tlc.make_client(args)


def _write_seed(client, seed):
    """Write a signed seed to AMPL_HI/AMPL_LO (the module uses its low 32 bits)."""
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_HI"], (seed >> 32) & 0xFFFF)
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_LO"], seed & 0xFFFFFFFF)


def _write_offset(client, code):
    """Write an unsigned 48-bit offset to OFFSET_HI/OFFSET_LO (HI low 16 bits)."""
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_OFFSET_HI"], (code >> 32) & 0xFFFF)
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_OFFSET_LO"], code & 0xFFFFFFFF)


def _fmt_norm(v):
    """Render a normalized-frequency value with a fixed number of decimals."""
    return f"{v:.6f}"


def _fmt_rel(v):
    """Render a relative amplitude (0..1) with a fixed number of decimals."""
    return f"{v:.6f}"


def _row(label, value, unit=""):
    """Aligned label/value line with an optional unit annotation."""
    return f"{label:<13}: {value}   ({unit})" if unit else f"{label:<13}: {value}"


# ---- amplitude / offset show helpers ----------------------------------------

def _show_amplitude(client):
    seed48 = assemble48(client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_HI"]),
                        client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_LO"]))
    rel = seed_to_rel(seed48)
    print(_row("Amplitude", _fmt_rel(rel), "relative 0..1"))


def _show_offset(client):
    code = assemble48(client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_OFFSET_HI"]),
                      client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_OFFSET_LO"]))
    norm = code_to_norm(code)
    print(_row("Offset", _fmt_norm(norm), "normalized"))


def main(argv=None):
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    # Connection / default register interface (TCP -> regio_server on the Pi).
    p.add_argument("--timeout", type=float, default=5.0,
                   help="connection/read timeout (default: 5.0)")

    sub = p.add_subparsers(dest="cmd")

    pa = sub.add_parser("amplitude",
                        help="set (or show) the amplitude (0..1 of full scale)")
    pa.add_argument("rel", nargs="?", type=float, default=None,
                    help="amplitude 0..1 (omit to show the current value)")

    po = sub.add_parser("offset",
                        help="set (or show) the normalized frequency offset")
    po.add_argument("norm", nargs="?", type=float, default=None,
                    help="normalized frequency offset (omit to show the current value)")

    args = p.parse_args(argv)
    if not args.cmd:
        p.print_help()
        return 1

    # Hand the transport args that make_client() expects (TCP-only here).  Host
    # and port are fixed (config.yml rpi_host + the regio_server TCP port).
    args.transport = "tcp"
    args.host = tlc.default_host()
    args.port = 4000
    client = _client(args)
    try:
        if args.cmd == "amplitude":
            if args.rel is None:
                _show_amplitude(client)
            else:
                seed, r = rel_to_seed(args.rel)
                _write_seed(client, seed)
                print(_row("Amplitude", _fmt_rel(r), "relative 0..1"))
        elif args.cmd == "offset":
            if args.norm is None:
                _show_offset(client)
            else:
                code = norm_to_code(args.norm)
                _write_offset(client, code)
                print(_row("Offset", _fmt_norm(args.norm), "normalized"))
        else:
            p.print_help()
            return 1
    finally:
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

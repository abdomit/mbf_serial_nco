#!/usr/bin/env python3
"""Send a signal over the link to the FPGA's TX generator.

The generator streams a constant value or a sine wave across the single-wire link
to the DAC.  `dc` and `sine` keep streaming; `status` shows the generator, the link
topology (internal loopback vs. the USER SMA GPIO connectors) and link state;
`freq` shows the measured link clock frequencies; `loopback on|off` routes the link
internally or over the two on-board USER SMA GPIO connectors.  The link baud rate is
fixed by the always-on transmitter (divider 0x10000, ~22.0 Mbaud).

Examples:
    tx_gen.py dc 0x12345678
    tx_gen.py sine 1000 --amp 0x7FFFFFFF
    tx_gen.py sine 1000 --offset 0x1000000      # sine + DC offset
    tx_gen.py loopback on                       # internal loopback (tx_o -> rx_i)
    tx_gen.py loopback off                      # external link on the USER SMA GPIO
    tx_gen.py status
"""

import argparse
import os
import sys

# mbf_serial_nco_client lives in the parent directory (software/host).
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
# dac_math (shared conversion helpers) is in the sibling lib/ directory.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lib"))

import mbf_serial_nco_client as tlc
from dac_math import assemble48


def _client(args):
    return tlc.make_client(args)


def _stream_status(client):
    ctrl = client.read(tlc.REGS["LINK_GEN_REGS_CTRL"])
    status = client.read(tlc.REGS["LINK_GEN_REGS_STATUS"])
    mode = ctrl & 0x3
    en = (ctrl >> 2) & 0x1
    names = {0: "manual", 1: "dc", 2: "sine"}
    print(f"gen CTRL   0x{ctrl:08x}  -> mode={names.get(mode, mode)} en={en}")
    print(f"gen STATUS 0x{status:08x}  -> streaming={status & 0x1}")
    # Show the parameters of the current waveform (the stored DC / sine config).
    try:
        if mode == 1:      # dc
            v = assemble48(client.read(tlc.REGS["LINK_GEN_REGS_DC_HI"]),
                            client.read(tlc.REGS["LINK_GEN_REGS_DC_LO"]))
            print(f"dc        0x{v:012x}")
        elif mode == 2:    # sine
            freq = client.read(tlc.REGS["LINK_GEN_REGS_FREQ"])
            amp = assemble48(client.read(tlc.REGS["LINK_GEN_REGS_AMPL_HI"]),
                              client.read(tlc.REGS["LINK_GEN_REGS_AMPL_LO"]))
            off = assemble48(client.read(tlc.REGS["LINK_GEN_REGS_DC_HI"]),
                              client.read(tlc.REGS["LINK_GEN_REGS_DC_LO"]))
            print(f"freq      0x{freq:08x}")
            print(f"amp       0x{amp:012x}")
            print(f"offset    0x{off:012x}")
        elif mode == 0:    # manual
            v = assemble48(client.read(tlc.REGS["LINK_GEN_REGS_DATA_HI"]),
                            client.read(tlc.REGS["LINK_GEN_REGS_DATA_LO"]))
            print(f"data      0x{v:012x}")
    except RuntimeError:
        pass               # waveform registers absent from an old firmware


def _loopback_status(client):
    """Print the UART-frame link topology (LOOPBACK register, sys map, bit 0).

    Reads the LOOPBACK register and prints whether the link is routed internally
    (tx_o -> rx_i) or over the two USER SMA GPIO connectors.  Tolerates firmware
    that predates the register (prints n/a instead of aborting).
    """
    addr = tlc.REGS["MBF_SERIAL_NCO_SYS_REGS_LOOPBACK"]
    try:
        lb = client.read(addr)
    except RuntimeError:
        print("loopback    n/a (register not in running firmware)")
        return
    on = lb & 0x1
    state = "internal (tx_o -> rx_i)" if on else "external (USER SMA GPIO)"
    print(f"loopback    0x{lb:08x}  -> {state}")


def main(argv=None):
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)

    # Connection / default register interface.  The host and TCP port are not
    # exposed on the CLI: they come from config.yml (rpi_host) and the fixed
    # regio_server port (4000).  They are set on args in main() for make_client().
    p.add_argument("--timeout", type=float, default=5.0,
                   help="connection/read timeout (default: 5.0)")

    sub = p.add_subparsers(dest="cmd")

    pdc = sub.add_parser("dc", help="stream a constant value")
    pdc.add_argument("value", help="constant value (int or Hi:Lo)")

    psine = sub.add_parser("sine", help="stream a sine wave")
    psine.add_argument("hz", help="frequency in Hz (e.g. 1000)")
    psine.add_argument("--amp", default="0x7FFFFFFF",
                       help="peak amplitude (default 0x7FFFFFFF)")
    psine.add_argument("--offset", default="0",
                       help="DC offset added to the sine (default 0)")

    sub.add_parser("status", help="show generator state + link counters")

    sub.add_parser("freq", help="show measured link clock frequencies (Hz)")

    pl = sub.add_parser("loopback", help="route the link internally or to the USER SMA GPIO connectors")
    pl.add_argument("state", choices=("on", "off"),
                    help="on = internal loopback (tx_o -> rx_i), off = external USER SMA GPIO link")

    args = p.parse_args(argv)

    # Hand the transport args that make_client() expects (TCP-only here).  Host
    # and port are fixed (config.yml rpi_host + the regio_server TCP port), not
    # taken from the CLI.
    args.transport = "tcp"
    args.host = tlc.default_host()
    args.port = 4000
    client = _client(args)
    try:
        if args.cmd == "dc":
            tlc.cmd_gen(client, "dc", args.value)

        elif args.cmd == "sine":
            tlc.cmd_gen(client, "sine", args.hz, amp=args.amp,
                        offset=args.offset)

        elif args.cmd == "status":
            _stream_status(client)
            _loopback_status(client)

        elif args.cmd == "loopback":
            val = 1 if args.state == "on" else 0
            addr = tlc.REGS["MBF_SERIAL_NCO_SYS_REGS_LOOPBACK"]
            try:
                client.write(addr, val)
            except RuntimeError:
                print("error: LOOPBACK register not in running firmware")
                return 1
            print(f"loopback {'on (internal tx_o -> rx_i)' if val else 'off (external USER SMA GPIO)'}")
            _loopback_status(client)

        elif args.cmd == "freq":
            tlc.cmd_freq(client)

        else:
            p.print_help()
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

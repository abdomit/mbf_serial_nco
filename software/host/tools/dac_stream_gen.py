#!/usr/bin/env python3
"""Driver for the AD9744 DAC sine generator.

Generates a continuous sine wave on the DAC output.  The frequency source is
`FREQ_SEL.sel`: it resets to **1**, so by default the DAC follows the external
48-bit `freq_ext_i` code (driven by the received link payload, `freq_ext_rx`).
`sine` takes the frequency as optional: with `<hz>` it forces `FREQ_SEL = 0` and
programs the legacy `FREQ` phase increment; without `<hz>` it just sets the
amplitude/DC and leaves `FREQ_SEL` as-is (so the DAC follows the link).

Examples:
    dac_stream_gen.py sine 1000              # full-scale 1 kHz sine (FREQ_SEL=0)
    dac_stream_gen.py sine 1000 --amp 0.5     # half amplitude
    dac_stream_gen.py sine 1000 --amp 0.5 --offset 0.5
    dac_stream_gen.py sine 0 --offset 0.5     # constant DC level
    dac_stream_gen.py sine --amp 0.8          # amp/DC only; frequency follows the link
    dac_stream_gen.py watch                   # poll RATE + mean
    dac_stream_gen.py status
"""

import argparse
import os
import sys
import time

# mbf_serial_nco_client is in the parent directory (software/host).
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
# dac_math (shared conversion helpers) is in the sibling lib/ directory.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lib"))

import mbf_serial_nco_client as tlc
from dac_math import rel_to_seed, FULL_SCALE, DAC_CLK_NOM


# Constants the enclosing registers do not expose directly.
# Nominal dac_clk (ADF4351 REFCLK) sample rate (210 MSPS); shared with the display
# normalisation in lib/dac_math.py (DAC_CLK_NOM).
# NOTE: `sine <hz>` converts Hz -> phase increment on this fixed 210 MSPS rate.  If
# the ADF4351 was programmed to a different frequency the emitted tone is off by that
# ratio; read the real rate back via `status`/`freq` (DAC_CLK_FREQ).
SAMPLE_RATE = DAC_CLK_NOM  # 210_000_000
# Full scale of the signed 32-bit waveform domain (== the AD9744 full scale).
# A relative value of 1.0 (or -1.0 for the offset) maps to +-FULL_SCALE.  Shared
# with output_ctrl.py / link_monitor.py via lib/dac_math.py.


def _client(args):
    return tlc.make_client(args)


def _assemble_s96(lo, mid, hi):
    """Assemble the 96-bit signed SUM accumulator from three 32-bit words."""
    v = (hi << 64) | ((mid & 0xFFFFFFFF) << 32) | (lo & 0xFFFFFFFF)
    if v & (1 << 95):
        v -= (1 << 96)
    return v


def _stream_status(client):
    """Report which frequency source is selected."""
    try:
        sel = client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_FREQ_SEL"]) & 0x1
    except RuntimeError:
        sel = None
    if sel is None:
        print("stream: freq source = n/a (FREQ_SEL not in running firmware)")
    else:
        src = "external (link payload freq_ext_rx)" if sel else "FREQ register (legacy)"
        print(f"stream: freq source = {src}  (FREQ_SEL={sel})")


def _sign32(v):
    """Interpret a 32-bit word as a signed value."""
    v &= 0xFFFFFFFF
    return v - (1 << 32) if v & (1 << 31) else v


def _read_mean(client):
    """Return (count, sum, mean, min, max) of the last completed ~10 Hz window.

    `ad9744_ctrl` computes CNT/SUM/MIN/MAX in RTL over a fixed ~10 Hz (100 ms)
    window and latches them at each window boundary, so a read always returns a
    complete, bounded window (the 32-bit count never wraps).  The sum/min/max are
    of the 14-bit DAC word (two's complement) written to the bus, so the mean is
    in the DAC-word domain (range ~-8192..8191), not the 48-bit sample domain the
    generator produces.  The window auto-publishes at ~10 Hz, so the values are
    read directly.  MIN/MAX are sign-extended to 32 bits.
    """
    cnt = client.read(tlc.REGS["AD9744_CTRL_REGS_CNT"]) & 0xFFFFFFFF
    s = _assemble_s96(client.read(tlc.REGS["AD9744_CTRL_REGS_SUM_LO"]),
                      client.read(tlc.REGS["AD9744_CTRL_REGS_SUM_MID"]),
                      client.read(tlc.REGS["AD9744_CTRL_REGS_SUM_HI"]))
    mean = (s / cnt) if cnt else None
    mn = _sign32(client.read(tlc.REGS["AD9744_CTRL_REGS_MIN"]))
    mx = _sign32(client.read(tlc.REGS["AD9744_CTRL_REGS_MAX"]))
    return cnt, s, mean, mn, mx


def _ctrl_status(client):
    rate = client.read(tlc.REGS["AD9744_CTRL_REGS_RATE"]) & 0xFFFFFFFF
    st = client.read(tlc.REGS["AD9744_CTRL_REGS_STATUS"])
    try:
        dac = client.read(tlc.REGS["AD9744_CTRL_REGS_DAC_CLK_FREQ"]) & 0xFFFFFFFF
    except RuntimeError:
        dac = 0
    print(f"ctrl RATE      {rate} samples/s")
    print(f"ctrl STATUS    0x{st:08x}  -> stream_active={st & 0x1} spi_busy={(st >> 1) & 0x1}")
    if dac:
        print(f"DAC_CLK        {dac} Hz  ({dac/1e6:.3f} MHz)")
    else:
        print("DAC_CLK        n/a (register not in running firmware)")
    cnt, s, mean, mn, mx = _read_mean(client)
    if cnt:
        print(f"CNT {cnt}   SUM {s}   mean {mean:.3f}")
        print(f"MIN {mn}   MAX {mx}  (14-bit DAC word)")
    else:
        print("CNT 0  (no samples; run `sine` or `reset` first)")


def _rel_to_dc(rel):
    """Relative offset -1..1 -> raw 48-bit signed DC register value (int)."""
    r = max(-1.0, min(1.0, float(rel)))
    return round(r * FULL_SCALE), r


def cmd_sine(client, hz, amp_rel, offset_rel):
    seed, amp = rel_to_seed(amp_rel)
    dc, off = _rel_to_dc(offset_rel)
    # The frequency is optional: FREQ_SEL resets to 1 (the external freq_ext_i =
    # received link payload drives the frequency), so omitting <hz> just sets the
    # amplitude/DC and leaves the source on link-follow.  Passing <hz> programs the
    # legacy FREQ phase increment and forces FREQ_SEL = 0 so it applies.
    if hz is not None:
        freq_hz = float(hz)
        # Fixed 210 MSPS sample rate (dac_clk; the generator emits every cycle).
        client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_FREQ_SEL"], 0)
        phase_inc = int(round(freq_hz * 2 ** 32 / SAMPLE_RATE)) & 0xFFFFFFFF
        client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_FREQ"], phase_inc)
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_HI"], (seed >> 32) & 0xFFFF)
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_LO"], seed & 0xFFFFFFFF)
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_DC_HI"], (dc >> 32) & 0xFFFF)   # sine offset
    client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_DC_LO"], dc & 0xFFFFFFFF)
    if hz is not None:
        print(f"stream generator: SINE {freq_hz:g} Hz @ {SAMPLE_RATE:,.0f} samples/s  (FREQ_SEL=0)")
        print(f"  freq   {freq_hz:g} Hz        -> FREQ phase_inc 0x{phase_inc:08x}")
    else:
        sel = client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_FREQ_SEL"]) & 0x1
        src = "link payload freq_ext_rx" if sel else "legacy FREQ register"
        print(f"stream generator: sine amp/DC set; freq source = {src}  (FREQ_SEL={sel})")
    print(f"  amp    rel {amp:.6f}  -> AMPL x0 seed 0x{seed & 0xFFFFFFFF:08x}  (signed {seed:d})")
    print(f"  offset rel {off:.6f}  -> DC       0x{dc & 0xFFFFFFFFFFFF:012x}  (signed {dc:d})")


def _watch(client, interval, iterations=None):
    n = 0
    while True:
        try:
            rate = client.read(tlc.REGS["AD9744_CTRL_REGS_RATE"]) & 0xFFFFFFFF
            cnt, s, mean, mn, mx = _read_mean(client)
        except RuntimeError as exc:
            print(f"read failed: {exc}", file=sys.stderr)
            return 1
        mean_s = f"{mean:.3f}" if mean is not None else "n/a"
        print(f"[{n:04d}] {time.strftime('%H:%M:%S')}  rate={rate:>9d} samples/s  "
              f"cnt={cnt:>10d}  min={mn:>6d}  max={mx:>6d}  mean={mean_s}")
        n += 1
        if iterations is not None and n >= iterations:
            return 0
        time.sleep(interval)


def build_arg_parser():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    # Connection / default register interface (TCP -> regio_server on the Pi).
    p.add_argument("--host", default=tlc.default_host(),
                   help="regio_server host (default from config.yml rpi_host)")
    p.add_argument("--port", type=int, default=4000,
                   help="regio_server TCP port (default: 4000)")
    p.add_argument("--timeout", type=float, default=5.0,
                   help="connection/read timeout (default: 5.0)")
    # Stream-generator common configuration.

    sub = p.add_subparsers(dest="cmd")

    ps = sub.add_parser("sine", help="configure the free-running sine wave (frequency optional: omit it to follow the link payload / FREQ_SEL)")
    ps.add_argument("hz", nargs="?", type=float, default=None,
                    help="frequency in Hz (optional; omit to leave FREQ_SEL as-is, so the "
                         "DAC follows the received link payload by default; 0 gives a constant DC level)")
    ps.add_argument("--amp", type=float, default=1.0,
                    help="peak amplitude, relative to full scale 0..1 "
                         "(default 1.0 = full scale)")
    ps.add_argument("--offset", type=float, default=0.0,
                    help="signed DC offset added to the sine, relative to full "
                         "scale -1..1 (default 0 = none)")

    sub.add_parser("status", help="show ctrl status, rate and mean")
    sub.add_parser("rate", help="show live samples/s (ctrl RATE)")
    sub.add_parser("stats", help="last ~10 Hz window CNT/SUM, mean = sum/count")
    sub.add_parser("reset", help="clear the CNT/SUM window (ctrl RST)")
    sub.add_parser("gen-reset", help="reset the stream-generator datapath (dac_clk domain "
                                     "RST); useful after reconfiguring the ADF4351")
    sub.add_parser("freq", help="show measured dac_clk frequency (Hz)")

    pss = sub.add_parser("freq-sel", help="select the sine frequency source: "
                                          "0 = legacy FREQ register, 1 = external 48-bit freq_ext_i")
    pss.add_argument("sel", type=int, choices=(0, 1),
                     help="0 = legacy FREQ phase increment, 1 = external freq_ext_i")

    pw = sub.add_parser("watch", help="poll RATE + mean repeatedly")
    pw.add_argument("--interval", type=float, default=1.0,
                    help="poll interval in seconds (default 1.0)")
    pw.add_argument("--iterations", type=int, default=None,
                    help="stop after this many samples (default: run forever)")

    return p


def main(argv=None):
    args = build_arg_parser().parse_args(argv)
    if not args.cmd:
        build_arg_parser().print_help()
        return 1

    # Hand the transport args that make_client() expects (TCP-only here).
    args.transport = "tcp"
    client = _client(args)
    try:
        if args.cmd == "sine":
            cmd_sine(client, args.hz, args.amp, args.offset)
        elif args.cmd == "status":
            _stream_status(client)
            _ctrl_status(client)
        elif args.cmd == "rate":
            print(f"{client.read(tlc.REGS['AD9744_CTRL_REGS_RATE']) & 0xFFFFFFFF} samples/s")
        elif args.cmd == "stats":
            cnt, s, mean, mn, mx = _read_mean(client)
            if cnt:
                print(f"CNT {cnt}  SUM {s}  mean {mean:.3f}")
                print(f"MIN {mn}  MAX {mx}  (14-bit DAC word)")
            else:
                print("CNT 0  (no samples; run `sine` or `reset` first)")
        elif args.cmd == "reset":
            client.write(tlc.REGS["AD9744_CTRL_REGS_RST"], 1)
            print("CNT/SUM window reset")
        elif args.cmd == "gen-reset":
            client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_RST"], 1)
            print("stream-generator datapath reset (dac_clk domain)")
        elif args.cmd == "freq":
            dac = client.read(tlc.REGS["AD9744_CTRL_REGS_DAC_CLK_FREQ"]) & 0xFFFFFFFF
            if dac:
                print(f"{dac} Hz  ({dac/1e6:.3f} MHz)")
            else:
                print("n/a (register not in running firmware)")
        elif args.cmd == "freq-sel":
            client.write(tlc.REGS["AD9744_STREAM_GEN_REGS_FREQ_SEL"], args.sel)
            label = {0: "legacy FREQ register", 1: "external freq_ext_i"}[args.sel]
            print(f"stream-generator frequency source -> {label}")
        elif args.cmd == "watch":
            return _watch(client, args.interval, args.iterations)
        else:
            build_arg_parser().print_help()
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

#!/usr/bin/env python3
"""Live, interactive link monitor: polls the RX statistics (frame/CRC/frame-error
counts, LOST_CNT), the received-data statistics (n + mean/min/max/std) and the DAC
output block every --interval (0.5 s), showing per-second rates.  The map derives
from the Cheby constants; the tool talks TCP to regio_server, one connection per
refresh so it doesn't hold the single-connection server.

On a terminal the dashboard is interactive (the refresh keeps running between keys):

    r      reset the link_rx statistics (write STAT_RST)
    c      reset the link_stats cumulative window (write STATS_RST)
    u      cycle the received-payload display unit (norm -> hz -> raw -> norm)
    m      toggle the all-time cumulative data-statistics window
    q      quit

The unit is no longer a flag: it starts as 'norm' and cycles with 'u'.  'raw' is
the signed 48-bit value, 'hz' the frequency the 48-bit code represents (code *
freq_rf / (2^48 - 1)), and 'norm' the normalized frequency where the full-scale
freq_rf maps to harmonic_number (both config.yml values).  The payload is a signed
48-bit field (bit47 = sign) but the hz/norm views treat it as the unsigned code, so
they agree with the raw statistics only for codes < 2^47 (~176 MHz, half full
scale); a window that straddles that boundary mixes both interpretations.

In addition to the RX stats, the dashboard always shows the DAC output block
(amplitude, offset, generated-frequency stats) matching what output_ctrl.py
amplitude/offset report.  Amplitude is relative 0..1; the frequency offset is
normalized, but the generated-frequency statistics follow the selected unit (the
frequency is normalized, shown in Hz with a 'Hz' suffix, or shown as the raw
phase-increment for norm/hz/raw respectively).
"""
import argparse
import contextlib
import datetime
import os
import select
import sys
import termios
import time
import tty

# Resolve the shared register-access core and the Cheby-generated constants
# (sibling ../common and ../generated), the same way mbf_serial_nco_client.py does.
_HERE = os.path.dirname(os.path.abspath(__file__))
for _p in (os.path.join(_HERE, "..", "generated"), os.path.join(_HERE, "..", "common"),
           os.path.join(_HERE, "generated"), _HERE):
    if os.path.isfile(os.path.join(_p, "mbf_serial_nco_sys_regs.py")):
        sys.path.insert(0, _p)
        break

# Reuse mbf_serial_nco_client so register names / offsets / bit fields stay derived
# from the Cheby constants (do not hard-code them here).  regio_client / host_config
# live in the sibling lib/ directory.
sys.path.insert(0, os.path.join(_HERE, "lib"))
try:
    import mbf_serial_nco_client as tlc
    from regio_client import TcpClient
    from host_config import default_host, freq_rf, harmonic_number
    from dac_math import (CODE_MASK, DAC_CLK_NOM, TWO_48, assemble48, seed_to_rel,
                          code_to_norm, phase_to_norm)
except ImportError as exc:  # pragma: no cover - missing generated map / runtime
    sys.exit(f"error: {exc}\nRun scripts/gen_regmap.sh to generate "
             "software/generated/{mbf_serial_nco_sys_regs,link_tx_regs,link_rx_regs,"
             "link_stats_regs}.py.")

CLEAR = "\033[2J\033[H"          # ANSI: wipe screen, return home
UNITS = ("norm", "hz", "raw")    # received-payload display unit cycle order
LEGEND = ("keys\n"
          "  [r] reset RX statistics\n"
          "  [c] clear cumulative statistics\n"
          "  [u] cycle unit (norm/hz/raw)\n"
          "  [m] toggle cumulative window\n"
          "  [q] quit")

# The received payload (data_lo_o/data_hi_o -> freq_ext_rx) is the DAC's 48-bit
# frequency code: linear, 0 -> 0 Hz and 0xFFFFFFFFFFFF -> FREQ_RF Hz, where FREQ_RF
# is the project config value (config.yml: freq_rf, the ad9744_stream_gen FREQ_RF
# generic default).  Used to turn the code into a frequency for the 'hz'/'norm'
# displays; 'raw' keeps the signed 48-bit value link_stats accumulates (bit47 = sign).
# These come from the single project config file (config.yml), so the RTL mapping
# and the host display can never diverge.
DEFAULT_PORT     = 4000                  # regio_server TCP port
FREQ_RF          = float(freq_rf())      # full-scale RF frequency of the 48-bit code (Hz)
HARMONIC_NUMBER  = float(harmonic_number())  # normalized display: full-scale freq -> this value

# (register, snapshot-key) in read order.  The rest are the RX module's own
# counters; the received-payload statistics live in link_stats_regs (rx_stats).
REG_SNAPS = [
    ("LINK_RX_REGS_FRAME_RX_CNT",      "frame_rx"),
    ("LINK_RX_REGS_CRC_ERR_CNT",       "crc_err"),
    ("LINK_RX_REGS_FRAME_ERR_CNT",     "frame_err"),
    ("LINK_RX_REGS_LOST_CNT",          "lost"),
]


# ---- DAC output (mirrors output_ctrl.py) --------------------------------------
# The amplitude/offset/generated-frequency statistics reported by output_ctrl.py.
# The conversion math lives in lib/dac_math.py (shared with output_ctrl.py) so
# link_monitor renders the *same* values without coupling to that tool: amplitude
# is relative 0..1, offset is normalized, and the frequency stats follow the
# selected unit.

def dac_snapshot(client):
    """Read the DAC output-control values (amplitude, offset, frequency stats).

    Mirrors output_ctrl.py.  Each read tolerates a register absent from the
    running firmware (RuntimeError -> None, rendered as 'n/a').
    """
    amp = None
    try:
        seed48 = assemble48(
            client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_HI"]),
            client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_AMPL_LO"]))
        amp = seed_to_rel(seed48)
    except RuntimeError:
        pass
    off = None
    try:
        code = assemble48(
            client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_OFFSET_HI"]),
            client.read(tlc.REGS["AD9744_STREAM_GEN_REGS_OFFSET_LO"]))
        off = code_to_norm(code)
    except RuntimeError:
        pass
    phase = None
    try:
        phase = tlc._derive_phase_stats(tlc.read_stream_gen_phase_stats(client))
    except RuntimeError:
        pass
    return {"amplitude": amp, "offset": off, "phase": phase}


def make_client(args):
    """Open a TCP regio_server client, same as mbf_serial_nco_client."""
    return TcpClient(args.host, DEFAULT_PORT, args.timeout)


def snapshot(client):
    """Read every RX-related register.  Returns {key: value} with None on a bus error."""
    out = {}
    for reg, key in REG_SNAPS:
        try:
            out[key] = client.read(tlc.REGS[reg])
        except RuntimeError:
            out[key] = None    # register not in the running firmware
    # Data statistics (link_stats_regs): sample count (n) + mean/min/max/std,
    # per-second and cumulative.  read_rx_stats tolerates registers absent from
    # old firmware.
    out["rx_stats"] = tlc.read_rx_stats(client)
    # DAC output-control values (amplitude/offset/frequency stats), as shown by
    # output_ctrl.py.
    out["dac"] = dac_snapshot(client)
    return out


def _rate(delta, dt):
    return 0.0 if dt <= 0 else delta / dt


def render_data_stats(rx_stats, unit, show_cumulative=False):
    """Render the received-payload statistics converted to the display `unit`.

    min/max/mean/std are re-expressed from the raw 48-bit payload using the chosen
    unit: 'raw' shows the signed 48-bit value, 'hz' the frequency the code
    represents (code * FREQ_RF / (2^48 - 1)), and 'norm' the normalized frequency
    where the full-scale FREQ_RF maps to HARMONIC_NUMBER (both config.yml values).
    The sample count (n) is the data rate for the last-second window, so it is
    shown once instead of a redundant frame/s line.  Each statistic sits on its
    own line; 'norm' shows 6 digits after the dot.  The last-second row is always
    shown; the all-time cumulative row is only shown when `show_cumulative` is set.
    """
    s_hz  = FREQ_RF / CODE_MASK
    s_nrm = HARMONIC_NUMBER / CODE_MASK

    def code(v):
        return int(v) & CODE_MASK          # unsigned 48-bit frequency code

    def _fmt_scaled(x):
        # Hz values span a huge range (sub-mHz to MHz); use significant digits so a
        # small value is not rounded to 0.000, and suffix with 'Hz'.  The normalized
        # view (0..992) is shown with a fixed 6 digits after the dot.
        if unit == "norm":
            return f"{x:.6f}"
        return "0 Hz" if x == 0 else f"{x:.6g} Hz"

    def fminmax(v):
        if v is None:
            return "n/a"
        if unit == "raw":
            return f"{int(v)}"             # signed value, as today (no thousands sep)
        c = code(v)
        return _fmt_scaled(c * (s_hz if unit == "hz" else s_nrm))

    def favg(v):
        if v is None:
            return "n/a"
        if unit == "raw":
            return f"{v:.2f}"
        c = code(v)
        return _fmt_scaled(c * (s_hz if unit == "hz" else s_nrm))

    def fstd(v):
        if v is None:
            return "n/a"
        if unit == "raw":
            return f"{v:.2f}"
        # a spread scales linearly with the unit factor (no code wrap needed)
        return _fmt_scaled(v * (s_hz if unit == "hz" else s_nrm))

    lines = ["received-data statistics"]
    d = tlc._derive_stats(rx_stats)
    windows = [("last second", "1s")]
    if show_cumulative:
        windows.append(("cumulative", "cum"))
    for label, key in windows:
        st = d.get(key)
        if st is None:
            lines.append(f"  {label} : n/a (no samples)")
            continue
        lines.append(f"  {label} : n={st['count']:,}")
        for name, fn, val in (("mean", favg,    st["avg"]),
                              ("min", fminmax, st["min"]),
                              ("max", fminmax, st["max"]),
                              ("std", fstd,    st["std"])):
            lines.append(f"    {name:<6} {fn(val)}")
    return lines


def render_dac_output(dac, unit):
    """Render the DAC output block (amplitude/offset/generated-frequency stats).

    Mirrors output_ctrl.py: amplitude is relative 0..1 and the frequency offset is
    normalized.  The generated-frequency stats (mean/min/max/std) follow the selected
    `unit`: 'norm' shows the normalized frequency, 'hz' the frequency in Hz (with a
    'Hz' suffix), and 'raw' the raw phase-increment value.  A value of None (register
    not in the running firmware) is shown as 'n/a'."""
    if dac is None:
        return ["DAC output  n/a"]
    amp, off, ph = dac.get("amplitude"), dac.get("offset"), dac.get("phase")
    if amp is None and off is None and ph is None:
        return ["DAC output  n/a"]

    def _fmt(v):
        return "n/a" if v is None else f"{v:.6f}"

    def _freq(v, name):
        """Format a phase-increment statistic in the selected unit."""
        if v is None:
            return "n/a"
        if unit == "raw":
            return f"{int(v)}" if name in ("min", "max") else f"{v:.2f}"
        if unit == "hz":
            hz = v * DAC_CLK_NOM / TWO_48
            return f"{hz:.6g} Hz"
        return _fmt(phase_to_norm(v, DAC_CLK_NOM))

    lines = ["DAC output"]
    lines.append(f"  {'Amplitude':<13}: {_fmt(amp)}   (relative 0..1)")
    lines.append(f"  {'Freq. Offset':<13}: {_fmt(off)}")
    lines.append("")
    lines.append("  Frequency (last ~10 Hz window)")
    if ph is None:
        lines.append("    n/a (no complete window yet)")
    else:
        for name, key in (("mean", "avg"), ("min", "min"),
                          ("max", "max"), ("std", "std")):
            lines.append(f"    {name:<6} {_freq(ph[key], name)}")
    return lines


def render(now, snap, prev, dt, unit, show_cumulative=False):
    """Build the dashboard block.  prev is the prior snapshot (or None); dt is the
    seconds elapsed between the two snapshots (0 on the first).  `unit` selects how
    the received payload is shown ('raw'/'hz'/'norm'); FREQ_RF is the 48-bit code's
    full-scale frequency used for the 'hz' conversion (the 'norm' view is
    independent of it: it is full-scale code -> HARMONIC_NUMBER).  `show_cumulative`
    adds the all-time cumulative data statistics to the block."""
    lines = []
    lines.append(f"mbf_serial_nco link monitor  —  {now.strftime('%H:%M:%S')}  ({unit})")
    lines.append("=" * 62)
    lines.append("link status")

    if snap.get("frame_rx") is None:
        lines.append("  counters  n/a  (register map not in the running firmware)")
    else:
        for label, key in (("frames rx", "frame_rx"),
                           ("CRC errors", "crc_err"),
                           ("frame errors", "frame_err"),
                           ("lost frames", "lost")):
            val = snap.get(key)
            if val is None:
                lines.append(f"  {label:<12} n/a")
                continue
            rate = _rate(val - (prev.get(key) if prev and prev.get(key) is not None
                                else val), dt)
            lines.append(f"  {label:<12} {val:>12,}   (+{rate:8.1f}/s)")

    lines.append("-" * 62)

    # Data statistics block (sample count (n) + mean/min/max/std, per-second and,
    # when the cumulative window is toggled, all-time cumulative), re-expressed in
    # the selected unit.
    if snap.get("rx_stats"):
        lines.extend(render_data_stats(snap["rx_stats"], unit, show_cumulative))
    else:
        lines.append("received-data statistics  n/a")

    # DAC output block (amplitude/offset/generated-frequency stats), as shown by
    # output_ctrl.py; the frequency block follows the selected unit.
    lines.append("-" * 62)
    lines.extend(render_dac_output(snap.get("dac"), unit))

    lines.append("=" * 62)
    return "\n".join(lines)


@contextlib.contextmanager
def cbreak_stdin():
    """Put stdin into cbreak mode (no line buffering, no echo) so a single keypress
    is delivered immediately.  Restores the terminal on exit; a no-op when stdin is
    not a TTY (e.g. piped), so the monitor still runs headless."""
    if not sys.stdin.isatty():
        yield
        return
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd)
        yield
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)


def poll_keys():
    """Return the characters typed since the last poll, without blocking.

    On a non-TTY stdin (piped) an empty list is returned.  Reads raw bytes so a
    single keypress is returned without waiting for a newline.
    """
    keys = []
    if sys.stdin.isatty():
        rlist, _, _ = select.select([sys.stdin], [], [], 0)
        if rlist:
            try:
                data = os.read(sys.stdin.fileno(), 256)
            except OSError:
                data = b""
            keys = [chr(b) for b in data]
    return keys


def main(argv=None):
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--timeout", type=float, default=5.0,
                   help="connection/read timeout in seconds (default: 5.0)")
    p.add_argument("--interval", "-i", type=float, default=0.5,
                   help="refresh interval in seconds (default: 0.5)")
    args = p.parse_args(argv)

    # Host is not a CLI option: it comes from config.yml (rpi_host).
    args.host = default_host()

    # Refresh-state the interactive keys mutate (r/c/u/m below).
    unit = "norm"
    show_cumulative = False
    running = True

    t0 = time.monotonic()
    prev, prev_t = None, t0

    def reset_once(reg, label):
        """One-shot register write (opened/closed around it so we don't hold the
        single-connection regio_server); logged to stderr, errors are non-fatal."""
        c = None
        try:
            c = make_client(args)
            c.write(tlc.resolve(reg), 1)
            print(f"{label} reset", file=sys.stderr)
        except Exception as exc:
            print(f"warning: {label} reset failed: {exc}", file=sys.stderr)
        finally:
            if c is not None:
                try:
                    c.close()
                except Exception:
                    pass

    with cbreak_stdin():
        try:
            while running:
                start = time.monotonic()
                # One connection per refresh: hold it only for the reads, then release
                # it so other tools can use the single-connection regio_server.
                client = None
                snap = None
                err = None
                try:
                    client = make_client(args)
                    snap = snapshot(client)
                except Exception as exc:      # e.g. driver holds the server mid-transaction
                    err = exc
                finally:
                    if client is not None:
                        try:
                            client.close()
                        except Exception:
                            pass

                now = datetime.datetime.now()
                sys.stdout.write(CLEAR)
                if snap is not None:
                    dt = start - prev_t
                    sys.stdout.write(render(now, snap, prev, dt, unit,
                                            show_cumulative) + "\n")
                    prev, prev_t = snap, start
                else:
                    sys.stdout.write(f"mbf_serial_nco link monitor  —  {now.strftime('%H:%M:%S')}\n")
                    sys.stdout.write("=" * 62 + "\n")
                    sys.stdout.write(f"  refresh skipped (link busy): {err}\n")
                    sys.stdout.write("=" * 62 + "\n")
                if sys.stdin.isatty():
                    sys.stdout.write(LEGEND + "\n")
                sys.stdout.flush()

                # Handle a keypress without pausing the refresh loop.
                for key in poll_keys():
                    if key in ("q", "Q"):
                        running = False
                    elif key in ("r", "R"):
                        reset_once("STAT_RST", "RX statistics (link_rx)")
                    elif key in ("c", "C"):
                        reset_once("STATS_RST", "cumulative data statistics (link_stats)")
                    elif key in ("u", "U"):
                        unit = UNITS[(UNITS.index(unit) + 1) % len(UNITS)]
                    elif key in ("m", "M"):
                        show_cumulative = not show_cumulative

                # Sleep the remainder of the interval so the cycle stays ~periodic.
                remain = args.interval - (time.monotonic() - start)
                if remain > 0:
                    time.sleep(remain)
        except KeyboardInterrupt:
            print("\nstopped.", file=sys.stderr)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as exc:  # connection/reply errors -> stderr, exit non-zero
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(1)

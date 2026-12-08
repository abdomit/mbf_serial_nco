#!/usr/bin/env python3
"""sweep_delay.py -- interactive AD9744 clock/data-delay sweep tuner.

Walks the source-synchronous delay applied to the AD9744 DB output bus in
single-tap steps and applies it live to the FPGA, so you can find the
clock-to-data alignment that centres the data in the AD9744 setup/hold window.

The delay is a single "position" built from two registers so you never have to
manage the edge yourself:

    DAC_CLK_DELAY   (0..31)  IDELAY tap on the recovered dac_clk (~78 ps/tap)
    DAC_DATA_EDGE   (0|1)    launch edge: 0 = rising (default), 1 = falling
                                  (a half-period shift ~2.38 ns @ 210 MHz)

Position p in [0..63] maps to p = edge*32 + tap.  When you push past the end
of the IDELAY range on one edge the tool *automatically* switches to the other
edge (transparent), but it prints a clear line when an edge change happens so
you always know which edge you are on.

Keys (raw terminal):
    '+' / '='  : increase delay (one tap; auto edge swap at limits)
    '-' / '_'  : decrease delay (one tap; auto edge swap at limits)
    ']'                    : increase delay by BIG_STEP taps (default 8)
    '['                    : decrease delay by BIG_STEP taps (default 8)
    'r'                    : re-read + re-display dac_clk frequency
    'h' / '?'              : show this help
    'q' / Ctrl-C           : quit

Non-interactive:
    --show                 : print the current edge/tap/effective delay and quit
    --set <pos>            : set position (0..63) and quit
    --set <edge>:<tap>     : set explicit edge (0|1):tap(0..31) and quit

Transport default is TCP to the Raspberry Pi regio_server (--host/--port)."""

import argparse
import os
import sys
import time

_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.join(_HERE, "..", "..")     # software/ (generated, common)
for _p in (os.path.join(_ROOT, "generated"), os.path.join(_HERE, "generated")):
    if os.path.isfile(os.path.join(_p, "ad9744_ctrl_regs.py")):
        sys.path.insert(0, _p)
        break
for _p in (os.path.join(_ROOT, "common"), _HERE):
    if os.path.isfile(os.path.join(_p, "regio_lib.py")):
        sys.path.insert(0, _p)
        break

# regio_client / host_config live in software/host/lib (the parent of tools/).
sys.path.insert(0, os.path.join(_HERE, "..", "lib"))

try:
    import ad9744_ctrl_regs as _rm
except ImportError:
    sys.exit("ad9744_ctrl_regs constants not found; run scripts/gen_regmap.sh first.")

try:
    from regio_lib import RegClient
    from regio_client import TcpClient
    from host_config import default_host
except ImportError:
    sys.exit("regio_lib / regio_client / host_config not found in software/host (or lib/).")


# --- register addresses (ad9744_ctrl_regs, base 0x240) ----------------------- #
REG_BASE = 0x240
DAC_CLK_DELAY = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_DAC_CLK_DELAY
DAC_CLK_DELAY_LD = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_DAC_CLK_DELAY_LD
DAC_DATA_EDGE = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_DAC_DATA_EDGE
DAC_CLK_FREQ = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_DAC_CLK_FREQ

# --- tuning constants -------------------------------------------------------- #
N_TAPS = 32               # IDELAY taps 0..31
MAX_POS = 2 * N_TAPS - 1  # 63 = falling edge, tap 31
TAP_PS = 78.0             # IDELAY tap size (REFCLK = 200 MHz -> 78 ps)
NOM_FREQ_HZ = 210_000_000  # fallback dac_clk if the counter reads 0
BIG_STEP = 8              # number of taps per press of ']' / '['

# --- ANSI colour (only when stdout is a TTY, so piped output stays plain) ---- #
USE_COLOR = sys.stdout.isatty()
if USE_COLOR:
    BOLD, RESET = "\x1b[1m", "\x1b[0m"
    GREEN, YELLOW = "\x1b[32m", "\x1b[33m"
    CYAN, MAGENTA = "\x1b[36m", "\x1b[35m"
else:
    BOLD = RESET = GREEN = YELLOW = CYAN = MAGENTA = ""

HELP_KEYS = [
    ("+ / =",     "increase delay (one tap; auto edge swap)"),
    ("- / _",     "decrease delay (one tap; auto edge swap)"),
    ("]",          f"increase delay ({BIG_STEP} taps; auto edge swap)"),
    ("[",          f"decrease delay ({BIG_STEP} taps; auto edge swap)"),
    ("r",          "re-read / re-display dac_clk frequency"),
    ("h / ?",      "show this help"),
    ("q / Ctrl-C", "quit"),
]
_KEY_COL = 14   # width of the "  <key>" column so every description aligns
HELP = (
    f"{BOLD}sweep_delay keys{RESET}\n"
    + "".join(f"  {k:<{_KEY_COL - 2}}{d}\n" for k, d in HELP_KEYS)
    + "Position = edge*32 + tap; edge swaps automatically at the IDELAY range\n"
      "ends (announced below). Edge 0 = rising, 1 = falling (half-period shift).\n"
)


def make_client(args):
    if args.transport == "serial":
        return RegClient(args.uart, args.baud, args.timeout)
    return TcpClient(args.host, args.port, args.timeout)


def to_pos(edge, tap):
    return edge * N_TAPS + tap


def from_pos(pos):
    edge = pos // N_TAPS
    tap = pos % N_TAPS
    return edge, tap


def half_period_ns(freq_hz):
    if freq_hz <= 0:
        freq_hz = NOM_FREQ_HZ
    return 0.5 * (1e9 / freq_hz)   # half period in ns


def effective_ns(pos, freq_hz):
    edge, tap = from_pos(pos)
    return tap * TAP_PS / 1000.0 + edge * half_period_ns(freq_hz)


def describe(edge):
    return "FALLING" if edge else "RISING"


def apply(client, pos):
    """Write the edge + tap for position pos; return (edge, tap, reported_freq).

    A dropped/lost regio_server connection raises RuntimeError on the writes;
    surface it cleanly so an interactive sweep survives a link blip instead of
    tracebacking out of the middle of the session.
    """
    edge, tap = from_pos(pos)
    try:
        client.write(DAC_DATA_EDGE, edge)
        client.write(DAC_CLK_DELAY, tap)
        client.write(DAC_CLK_DELAY_LD, 1)
    except RuntimeError as exc:
        raise RuntimeError(f"lost link to regio_server while setting pos {pos}: {exc}")
    try:
        freq = client.read(DAC_CLK_FREQ)
    except RuntimeError:
        freq = 0
    return edge, tap, freq


def edge_color(edge):
    """Return the colour escape for the launch edge (GREEN=rising, YELLOW=falling)."""
    return GREEN if edge == 0 else YELLOW


def render(client, pos, prev_edge=None):
    """Apply pos, print the edge-switch announcement (if any) then a status line."""
    edge, tap, freq = apply(client, pos)
    if prev_edge is not None and edge != prev_edge:
        print(f"{BOLD}{edge_color(edge)}** EDGE SWITCH -> {describe(edge)} edge "
              f"(tap re-based to {tap}) **{RESET}")
    eff = effective_ns(pos, freq)
    freqs = f"{freq/1e6:.3f} MHz" if freq else "n/a"
    ec = edge_color(edge)
    print(f"{BOLD}[{pos:02d}]{RESET} edge={ec}{describe(edge):7s}{RESET} "
          f"tap={tap:2d}/31  delay~{eff:5.2f} ns   DAC_CLK={freqs}")
    return edge


def read_current_pos(client):
    try:
        edge = client.read(DAC_DATA_EDGE) & 1
        tap = client.read(DAC_CLK_DELAY) & 0x1F
    except RuntimeError:
        return 0
    return to_pos(edge, tap)


# --- raw-terminal input (keep OUTPUT post-processing so '\n' -> CRLF) -------- #
class RawInput(object):
    """Set the terminal for single-keystroke input but leave output processing on.

    We deliberately do NOT call tty.setraw(): it disables OPOST, which makes a
    multi-line print (help) 'stair-step' (missing CR) and look like garbage.
    Instead we only alter the input flags so keys arrive immediately.
    """

    def __enter__(self):
        self.fd = sys.stdin.fileno()
        self.saved = None
        if sys.stdin.isatty():
            import termios
            self.saved = termios.tcgetattr(self.fd)
            raw = self.saved[:]
            # lflag (index 3): drop echo + canonical mode; KEEP ISIG (Ctrl-C)
            raw[3] &= ~(termios.ECHO | termios.ICANON)
            raw[6][termios.VMIN] = 0    # VMIN : no minimum chars
            raw[6][termios.VTIME] = 0   # VTIME: non-blocking (use select to poll)
            termios.tcsetattr(self.fd, termios.TCSADRAIN, raw)
        return self

    def __exit__(self, *_):
        if self.saved is not None:
            import termios
            termios.tcsetattr(self.fd, termios.TCSADRAIN, self.saved)


def get_key(timeout=0.05):
    """Return a decoded key string, or None if no key within timeout."""
    try:
        import select
        r, _, _ = select.select([sys.stdin], [], [], timeout)
    except (ValueError, OSError):
        return None
    if not r:
        return None
    c = sys.stdin.read(1)
    if c == "\x1b":   # arrow / escape sequence
        seq = c
        for _ in range(2):
            r, _, _ = select.select([sys.stdin], [], [], 0.05)
            if not r:
                break
            seq += sys.stdin.read(1)
        return seq
    return c


def classify(k):
    if k in ("q", "Q"):
        return "quit"
    if k in ("+", "="):
        return "inc"
    if k in ("-", "_"):
        return "dec"
    if k in ("]", "}"):
        return "inc_big"
    if k in ("[", "{"):
        return "dec_big"
    if k in ("h", "H", "?"):
        return "help"
    if k in ("r", "R"):
        return "refresh"
    return None


def run_interactive(args):
    if not sys.stdin.isatty():
        sys.exit("sweep_delay: interactive mode requires a TTY. Use --set/--show, or run in a terminal.")

    client = make_client(args)
    try:
        pos = read_current_pos(client)
        print(f"{BOLD}=== AD9744 dac_clk / DB-delay sweep ==={RESET}")
        print(f"  '+'/=' +1, '-'/'_' -1, ']' +{BIG_STEP}, '[' -{BIG_STEP}, 'h' help, 'q' quit\n")
        with RawInput():
            edge = render(client, pos, prev_edge=None)
            while True:
                k = get_key()
                if k is None:
                    continue
                action = classify(k)
                if action == "quit":
                    print("bye")
                    break
                if action == "inc":
                    pos = min(pos + 1, MAX_POS)
                elif action == "dec":
                    pos = max(pos - 1, 0)
                elif action == "inc_big":
                    pos = min(pos + BIG_STEP, MAX_POS)
                elif action == "dec_big":
                    pos = max(pos - BIG_STEP, 0)
                elif action == "help":
                    print(HELP)
                    continue
                elif action == "refresh":
                    edge = render(client, pos, prev_edge=edge)
                    continue
                edge = render(client, pos, prev_edge=edge)
    finally:
        client.close()


def run_set(client, edge, tap):
    pos = to_pos(edge, tap)
    edge_now, tap_now, freq = apply(client, pos)
    eff = effective_ns(pos, freq)
    verb = f"  dac_clk={freq/1e6:.3f} MHz" if freq else ""
    print(f"set: edge={describe(edge_now)} tap={tap_now} pos={pos} "
          f"delay~{eff:.2f} ns{verb}")


def build_arg_parser():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--transport", choices=("tcp", "serial"), default="tcp")
    p.add_argument("--host", default=default_host())
    p.add_argument("--port", type=int, default=4000)
    p.add_argument("--uart", default="/dev/ttyUSB1")
    p.add_argument("--baud", type=int, default=115200)
    p.add_argument("--timeout", type=float, default=5.0)
    p.add_argument("--set", metavar="POS|EDGE:TAP", help="set delay position and exit")
    p.add_argument("--show", action="store_true", help="print current position and exit")
    return p


def main(argv=None):
    args = build_arg_parser().parse_args(argv)

    if args.show and not args.set:
        client = make_client(args)
        try:
            pos = read_current_pos(client)
            edge, tap = from_pos(pos)
            freq = 0
            try:
                freq = client.read(DAC_CLK_FREQ)
            except RuntimeError:
                pass
            verb = f"  dac_clk={freq/1e6:.3f} MHz" if freq else ""
            print(f"current: edge={describe(edge)} tap={tap} pos={pos} "
                  f"delay~{effective_ns(pos, freq):.2f} ns{verb}")
        finally:
            client.close()
        return 0

    if args.set:
        client = make_client(args)
        try:
            s = args.set
            if ":" in s:
                e, t = s.split(":", 1)
                run_set(client, int(e, 0) & 1, int(t, 0) & 0x1F)
            else:
                pos = int(s, 0)
                pos = max(0, min(MAX_POS, pos))
                run_set(client, pos // N_TAPS, pos % N_TAPS)
        finally:
            client.close()
        return 0

    try:
        run_interactive(args)
    except KeyboardInterrupt:
        print("\ninterrupted")
    except RuntimeError as exc:   # lost link / bad reply mid-session -> clean error
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

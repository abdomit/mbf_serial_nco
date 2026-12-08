#!/usr/bin/env python3
"""Register-map-aware client for the mbf_serial_nco FPGA.

Talks to the FPGA register interface (UART <-> Wishbone <-> xwb_crossbar -> eight
Cheby register slaves: mbf_serial_nco_sys_regs / link_tx_regs / link_rx_regs /
link_stats_regs / link_gen_regs / ad9744_ctrl_regs / ad9744_stream_gen_regs /
board_ctrl_regs) either:

  * over **TCP** to a `regio_server` (the default; run on the build host).  The
    server host defaults from `config.yml` (`rpi_host`) at the repo root - pass `--host`
    to override - or
  * directly over the USB **UART** (`--transport serial --uart /dev/ttyUSB1`).

The register map (names, offsets, bit fields) is derived automatically from the
Cheby-generated constants modules under software/generated/<map>.py (produced by
scripts/gen_regmap.sh from the per-module *.cheby in rtl/), so it knows every
register name and decodes bit fields.

Map / base (the crossbar routes each slave region at these bases; the Cheby maps
use relative offsets, so the per-map base is added here so software talks to the
absolute byte addresses the UART bridge expects):

  mbf_serial_nco_sys_regs (slave 0, 0x00)  : IDENT VERSION LOOPBACK GIT_REV GIT_DIRTY
  link_tx_regs       (slave 1, 0x80)  : STATUS (tx_busy) ERR_CTRL ERR_RATE ERR_STAT
                                        (transmitter is always-on: no auto_loop/BAUD/
                                        FRAME_TX_CNT)
  link_rx_regs       (slave 2, 0x100) : STATUS BAUD FRAME_RX_CNT CRC_ERR_CNT
                                        FRAME_ERR_CNT RX_SEQ LOST_CNT
  link_stats_regs    (slave 3, 0x180) : RST (reset cumul. stats) CNT_1S MIN/MAX/
                                        SUM/SUMSQ_1S CNT_CUM MIN/MAX/SUM/SUMSQ_CUM
  link_gen_regs      (slave 4, 0x200) : CTRL (mode+enable) FREQ AMPL_LO/HI
                                        DC_LO/HI DATA_LO/HI TRIG STATUS
  ad9744_ctrl_regs   (slave 5, 0x240) : RATE CNT SUM_LO/MID/HI MIN MAX (last ~10 Hz window)
                                        SPI_DATA/GO DAC_CLK_FREQ STATUS DAC_CLK_DELAY/LD EDGE
  ad9744_stream_gen_regs (slave 6, 0x280): FREQ AMPL_LO/HI DC_LO/HI RST (free-running sine)
                                         PHASE_RST/CNT/MIN/MAX/SUM/SUMSQ (phase-inc stats)
  board_ctrl_regs    (slave 7, 0x300) : FAN_PWM (duty, default 50%) CLK_TX_FREQ CLK_RX_FREQ
                                        (fan PWM + user LEDs + measured clk_tx/clk_rx)

The TX payload now comes from the **signal generator** (`link_gen_regs`): `loop`
streams a constant DC level, and `gen` configures a DC / sine waveform (FREQ is the
sine phase increment, host-computed from the desired frequency in Hz and the UART
frame rate).  The TX rate is now **fixed** by the always-on transmitter (divider
0x10000); the RX map still owns its BAUD divider, which `loop`/`gen` set
to 0x10000 to match.  The STATUS register is split by owner: TX reports
`tx_busy` (a streaming-started latch), RX reports `rx_lock`/`frame_ok`/
`crc_err`/`frame_err`, the generator reports `streaming`.

Data is big-endian; STATUS 0x00 = OK, 0x01 = bus error.  The actual raw bytes are
handled by regio_lib (RegClient for serial, TcpClient for the regio_server link).

Examples:
    mbf_serial_nco_client.py read IDENT                       # -> 0x00545831
    mbf_serial_nco_client.py read LINK_RX_REGS_STATUS         # rx_lock/frame_ok/...
    mbf_serial_nco_client.py loop 0xDEADBEEF 0xCAFEBABE       # stream a constant DC level
    mbf_serial_nco_client.py gen dc 0x7FFFFFFF                 # DC stream
    mbf_serial_nco_client.py gen sine 1000 --amp 0x7FFFFFFF    # 1 kHz sine
    mbf_serial_nco_client.py stats                             # frames + CRC/frame errors
    mbf_serial_nco_client.py dump                              # every register, fields decoded
"""

import argparse
import math
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
for _p in (os.path.join(_HERE, "..", "generated"), os.path.join(_HERE, "..", "common"),
           os.path.join(_HERE, "generated"), _HERE):
    if os.path.isfile(os.path.join(_p, "mbf_serial_nco_sys_regs.py")):
        sys.path.insert(0, _p)
        break

for _p in (os.path.join(_HERE, "..", "common"), _HERE):
    if os.path.isfile(os.path.join(_p, "regio_lib.py")):
        sys.path.insert(0, _p)
        break

# regio_client / host_config live in the sibling lib/ directory.
sys.path.insert(0, os.path.join(_HERE, "lib"))

from regio_lib import RegClient            # serial transport
from regio_client import TcpClient         # TCP transport (sibling, lib/)
from host_config import default_host

# --------------------------------------------------------------------------- #
# Register map, derived automatically from the Cheby-generated constants modules
# (software/generated/*.py, produced by scripts/gen_regmap.sh).  Do not maintain
# the map by hand: edit the module's *.cheby and re-run scripts/gen_regmap.sh.
# --------------------------------------------------------------------------- #
try:
    import mbf_serial_nco_sys_regs as _rm_sys
    import link_tx_regs as _rm_tx
    import link_rx_regs as _rm_rx
    import link_stats_regs as _rm_stats
    import link_gen_regs as _rm_gen
    import ad9744_ctrl_regs as _rm_adc
    import ad9744_stream_gen_regs as _rm_adgen
    import board_ctrl_regs as _rm_board
except ImportError:
    sys.exit(
        "Register-map constants not found. Run scripts/gen_regmap.sh (requires "
        "cheby) to generate software/generated/{mbf_serial_nco_sys_regs,link_tx_regs,"
        "link_rx_regs,link_stats_regs,link_gen_regs,ad9744_ctrl_regs,"
        "ad9744_stream_gen_regs,board_ctrl_regs}.py from the per-module "
        "*.cheby in rtl/{mbf_serial_nco_sys,link_tx,link_rx,link_stats,link_gen,"
        "ad9744,board_ctrl}, then retry."
    )


def _build_map(rm, prefix):
    """Introspect a Cheby-generated consts module -> (REGS, FIELDS), map-qualified.

    Each module defines ADDR_<PREFIX>_<REG> for each register offset and, for each
    field, <PREFIX>_<REG>_<FIELD>_WIDTH / _OFFSET (plus an ADDR_ alias at the
    owning register's offset).  Registers are the names with an ADDR_ define but
    no matching _WIDTH; fields are the _WIDTH names, grouped onto their register
    by prefix (longest register-name match wins).  `prefix` is the module's
    constant prefix, e.g. 'LINK_TX_REGS_'.  Register keys are fully qualified as
    '<MAP>_<REG>' (e.g. 'LINK_TX_REGS_ERR_CTRL') so registers with the same name in
    different maps (e.g. STATUS in TX and RX) don't collide.
    """
    g = vars(rm)
    addr_prefix = "ADDR_" + prefix
    field_seen = set()
    for k in g:  # preserve module definition order
        if k.startswith(prefix) and k.endswith("_WIDTH"):
            field_seen.add(k[len(prefix):-len("_WIDTH")])

    rel_regs = {}   # bare register name -> relative offset
    for k, v in g.items():
        if not k.startswith(addr_prefix):
            continue
        name = k[len(addr_prefix):]
        if name not in field_seen:   # field aliases share the register's ADDR_
            rel_regs[name] = v

    map_name = prefix.rstrip("_")
    regs = {f"{map_name}_{name}": v for name, v in rel_regs.items()}

    fields = {}
    for fprefix in field_seen:
        reg = None
        for r in rel_regs:   # longest register-name prefix wins
            if fprefix.startswith(r + "_") and (reg is None or len(r) > len(reg)):
                reg = r
        if reg is None:
            continue
        q = f"{map_name}_{reg}"
        shift = g.get(f"{prefix}{fprefix}_OFFSET", 0)
        width = g.get(f"{prefix}{fprefix}_WIDTH", 1)
        fields.setdefault(q, {})[fprefix[len(reg) + 1:].lower()] = (shift, width)

    return regs, fields


# Base byte address of each register map on the Wishbone bus (the crossbar routes
# each slave region at these bases).  The Cheby maps use relative offsets, decoded
# in RTL by the map's own address wrapping; add the per-map base so software talks
# to the absolute byte addresses the UART bridge expects.
REG_BASE = {
    "MBF_SERIAL_NCO_SYS_REGS_":      0x00,
    "LINK_TX_REGS_":            0x80,
    "LINK_RX_REGS_":            0x100,
    "LINK_STATS_REGS_":         0x180,
    "LINK_GEN_REGS_":           0x200,
    "AD9744_CTRL_REGS_":        0x240,
    "AD9744_STREAM_GEN_REGS_":  0x280,
    "BOARD_CTRL_REGS_":         0x300,
}


def build_regs():
    regs = {}
    fields = {}
    for _rm, _prefix in ((_rm_sys, "MBF_SERIAL_NCO_SYS_REGS_"),
                         (_rm_tx, "LINK_TX_REGS_"),
                         (_rm_rx, "LINK_RX_REGS_"),
                         (_rm_stats, "LINK_STATS_REGS_"),
                         (_rm_gen, "LINK_GEN_REGS_"),
                         (_rm_adc, "AD9744_CTRL_REGS_"),
                         (_rm_adgen, "AD9744_STREAM_GEN_REGS_"),
                         (_rm_board, "BOARD_CTRL_REGS_")):
        _r, _f = _build_map(_rm, _prefix)
        _base = REG_BASE[_prefix]
        regs.update({name: addr + _base for name, addr in _r.items()})
        for rname, fdict in _f.items():
            fields.setdefault(rname, {}).update(fdict)
    return regs, fields


REGS, FIELDS = build_regs()

# Friendly aliases for the reads/writes that aren't ambiguous across the three
# maps.  STATUS and BAUD exist in both the TX and RX maps, so they must be
# referenced with a qualified name (LINK_TX_REGS_STATUS / LINK_RX_REGS_BAUD).
ALIASES = {
    "IDENT": "MBF_SERIAL_NCO_SYS_REGS_IDENT",
    "VERSION": "MBF_SERIAL_NCO_SYS_REGS_VERSION",
    "CLK_TX_FREQ": "BOARD_CTRL_REGS_CLK_TX_FREQ",
    "CLK_RX_FREQ": "BOARD_CTRL_REGS_CLK_RX_FREQ",
    # signal generator (link_gen_regs, base 0x200)
    "GEN_CTRL": "LINK_GEN_REGS_CTRL",
    "GEN_FREQ": "LINK_GEN_REGS_FREQ",
    "GEN_AMPL_LO": "LINK_GEN_REGS_AMPL_LO",
    "GEN_AMPL_HI": "LINK_GEN_REGS_AMPL_HI",
    "GEN_DC_LO": "LINK_GEN_REGS_DC_LO",
    "GEN_DC_HI": "LINK_GEN_REGS_DC_HI",
    "GEN_DATA_LO": "LINK_GEN_REGS_DATA_LO",
    "GEN_DATA_HI": "LINK_GEN_REGS_DATA_HI",
    "GEN_TRIG": "LINK_GEN_REGS_TRIG",
    "GEN_STATUS": "LINK_GEN_REGS_STATUS",
    "ERR_CTRL": "LINK_TX_REGS_ERR_CTRL",
    "ERR_RATE": "LINK_TX_REGS_ERR_RATE",
    "ERR_STAT": "LINK_TX_REGS_ERR_STAT",
    "FRAME_RX_CNT": "LINK_RX_REGS_FRAME_RX_CNT",
    "CRC_ERR_CNT": "LINK_RX_REGS_CRC_ERR_CNT",
    "FRAME_ERR_CNT": "LINK_RX_REGS_FRAME_ERR_CNT",
    "RX_SEQ": "LINK_RX_REGS_RX_SEQ",
    "LOST_CNT": "LINK_RX_REGS_LOST_CNT",
    "STAT_RST": "LINK_RX_REGS_STAT_RST",
    "STATUS_TX": "LINK_TX_REGS_STATUS",
    "STATUS_RX": "LINK_RX_REGS_STATUS",
    "BAUD_RX": "LINK_RX_REGS_BAUD",
    # RX data statistics (link_stats_regs, base 0x180)
    "STATS_RST": "LINK_STATS_REGS_RST",
    "CNT_1S": "LINK_STATS_REGS_CNT_1S",
    "MIN_1S_LO": "LINK_STATS_REGS_MIN_1S_LO",
    "MIN_1S_HI": "LINK_STATS_REGS_MIN_1S_HI",
    "MAX_1S_LO": "LINK_STATS_REGS_MAX_1S_LO",
    "MAX_1S_HI": "LINK_STATS_REGS_MAX_1S_HI",
    "SUM_1S_LO": "LINK_STATS_REGS_SUM_1S_LO",
    "SUM_1S_MID": "LINK_STATS_REGS_SUM_1S_MID",
    "SUM_1S_HI": "LINK_STATS_REGS_SUM_1S_HI",
    "SUMSQ_1S_LO": "LINK_STATS_REGS_SUMSQ_1S_LO",
    "SUMSQ_1S_MID": "LINK_STATS_REGS_SUMSQ_1S_MID",
    "SUMSQ_1S_HI": "LINK_STATS_REGS_SUMSQ_1S_HI",
    "SUMSQ_1S_VHI": "LINK_STATS_REGS_SUMSQ_1S_VHI",
    "CNT_CUM": "LINK_STATS_REGS_CNT_CUM",
    "MIN_CUM_LO": "LINK_STATS_REGS_MIN_CUM_LO",
    "MIN_CUM_HI": "LINK_STATS_REGS_MIN_CUM_HI",
    "MAX_CUM_LO": "LINK_STATS_REGS_MAX_CUM_LO",
    "MAX_CUM_HI": "LINK_STATS_REGS_MAX_CUM_HI",
    "SUM_CUM_LO": "LINK_STATS_REGS_SUM_CUM_LO",
    "SUM_CUM_MID": "LINK_STATS_REGS_SUM_CUM_MID",
    "SUM_CUM_HI": "LINK_STATS_REGS_SUM_CUM_HI",
    "SUMSQ_CUM_LO": "LINK_STATS_REGS_SUMSQ_CUM_LO",
    "SUMSQ_CUM_MID": "LINK_STATS_REGS_SUMSQ_CUM_MID",
    "SUMSQ_CUM_HI": "LINK_STATS_REGS_SUMSQ_CUM_HI",
    "SUMSQ_CUM_VHI": "LINK_STATS_REGS_SUMSQ_CUM_VHI",
    "STATS_SNAP": "LINK_STATS_REGS_SNAP",
    # AD9744 DAC controller (ad9744_ctrl_regs, base 0x240) - ADF4351 SPI + clock
    "SPI_DATA": "AD9744_CTRL_REGS_SPI_DATA",
    "SPI_GO": "AD9744_CTRL_REGS_SPI_GO",
    "DAC_CLK_FREQ": "AD9744_CTRL_REGS_DAC_CLK_FREQ",
    "ADC_STATUS": "AD9744_CTRL_REGS_STATUS",
    # dac_clk IDELAY tap + data launch edge (source-synchronous alignment)
    "DAC_CLK_DELAY": "AD9744_CTRL_REGS_DAC_CLK_DELAY",
    "DAC_CLK_DELAY_LD": "AD9744_CTRL_REGS_DAC_CLK_DELAY_LD",
    "DAC_DATA_EDGE": "AD9744_CTRL_REGS_DAC_DATA_EDGE",
}


def resolve(value):
    """Map a register name (qualified, alias, or bare) or byte address to an int."""
    key = str(value).strip().upper()
    full = ALIASES.get(key, key)
    if full in REGS:
        return REGS[full]
    try:
        return int(key, 0)
    except ValueError:
        raise ValueError(
            f"unknown register/address {value!r} (use a name like IDENT, "
            "LINK_TX_REGS_ERR_CTRL / STATUS_TX, or a byte address like 0x08)"
        ) from None


def display_name(value):
    key = str(value).strip().upper()
    full = ALIASES.get(key, key)
    return full if full in REGS else key


def decode_fields(regname, word):
    reg = regname.upper()
    reg = ALIASES.get(reg, reg)
    if reg not in FIELDS:
        return ""
    parts = []
    for name, (shift, width) in FIELDS[reg].items():
        mask = (1 << width) - 1
        val = (word >> shift) & mask
        parts.append(f"{name}={'1' if val else '0'}" if width == 1 else f"{name}=0x{val:x}")
    return " (" + ", ".join(parts) + ")"


# --------------------------------------------------------------------------- #
# Multi-word statistics helpers (link_stats_regs).  The module exposes the raw
# count / min / max / sum / sum-of-squares accumulators; average and standard
# deviation are derived here (avg = sum/count, std = sqrt(sum_sq/count - avg^2)).
# --------------------------------------------------------------------------- #
def assemble_s64(lo, hi):
    """Assemble a signed 64-bit value from two 32-bit words (used for min/max:
    the module sign-extends the 48-bit payload to 64 bits)."""
    v = (hi << 32) | (lo & 0xFFFFFFFF)
    if v & (1 << 63):
        v -= (1 << 64)
    return v


def assemble_s96(lo, mid, hi):
    """Assemble the signed 96-bit SUM accumulator from three 32-bit words."""
    v = (hi << 64) | ((mid & 0xFFFFFFFF) << 32) | (lo & 0xFFFFFFFF)
    if v & (1 << 95):
        v -= (1 << 96)
    return v


def assemble_u128(lo, mid, hi, vhi):
    """Assemble the unsigned 128-bit SUMSQ accumulator from four 32-bit words."""
    return ((vhi & 0xFFFFFFFF) << 96) | ((hi & 0xFFFFFFFF) << 64) | \
           ((mid & 0xFFFFFFFF) << 32) | (lo & 0xFFFFFFFF)


def stats_avg_std(count, sum_, sumsq):
    """Return (avg, std) from the raw accumulators, or (None, None) if count == 0.

    avg = sum/count.  std is derived from the exact integer variance numerator
    (count*sumsq - sum^2): the float raw-moments form sqrt(sumsq/count - avg^2)
    is catastrophically cancelled once the mean is large relative to the spread
    (reachable with a 48-bit signed payload, mean up to 2^47), silently collapsing
    toward 0.  Here sum_ and sumsq are still exact Python ints, so the numerator
    is exact and one final sqrt gives a precise result.
    """
    if count <= 0:
        return None, None
    avg = sum_ / count
    vn = count * sumsq - sum_ * sum_           # = count^2 * variance, exact big int
    if vn <= 0:
        return avg, 0.0
    return avg, math.sqrt(vn) / count


def _assemble_u48(lo, hi):
    """Assemble an unsigned 48-bit value from two 32-bit words (LO contributes the
    low 32 bits, HI the low 16 bits of the upper word; the phase-increment
    statistics are unsigned)."""
    return ((hi & 0xFFFF) << 32) | (lo & 0xFFFFFFFF)


def _assemble_u96(lo, mid, hi):
    """Assemble the unsigned 96-bit PHASE_SUM accumulator from three 32-bit words."""
    return ((hi & 0xFFFFFFFF) << 64) | ((mid & 0xFFFFFFFF) << 32) | (lo & 0xFFFFFFFF)


def _assemble_u128(lo, mid, hi, vhi):
    """Assemble the unsigned 128-bit PHASE_SUMSQ accumulator from four 32-bit words."""
    return ((vhi & 0xFFFFFFFF) << 96) | ((hi & 0xFFFFFFFF) << 64) | \
           ((mid & 0xFFFFFFFF) << 32) | (lo & 0xFFFFFFFF)


# The ad9744_stream_gen phase-increment statistics read words, keyed by short name.
PHASE_STATS_KEYS = [
    ("CNT",     "AD9744_STREAM_GEN_REGS_PHASE_CNT"),
    ("MIN_LO",  "AD9744_STREAM_GEN_REGS_PHASE_MIN_LO"), ("MIN_HI", "AD9744_STREAM_GEN_REGS_PHASE_MIN_HI"),
    ("MAX_LO",  "AD9744_STREAM_GEN_REGS_PHASE_MAX_LO"), ("MAX_HI", "AD9744_STREAM_GEN_REGS_PHASE_MAX_HI"),
    ("SUM_LO",  "AD9744_STREAM_GEN_REGS_PHASE_SUM_LO"), ("SUM_MID", "AD9744_STREAM_GEN_REGS_PHASE_SUM_MID"),
    ("SUM_HI",  "AD9744_STREAM_GEN_REGS_PHASE_SUM_HI"),
    ("SUMSQ_LO", "AD9744_STREAM_GEN_REGS_PHASE_SUMSQ_LO"),
    ("SUMSQ_MID", "AD9744_STREAM_GEN_REGS_PHASE_SUMSQ_MID"),
    ("SUMSQ_HI", "AD9744_STREAM_GEN_REGS_PHASE_SUMSQ_HI"),
    ("SUMSQ_VHI", "AD9744_STREAM_GEN_REGS_PHASE_SUMSQ_VHI"),
]


def read_stream_gen_phase_stats(client):
    """Read every ad9744_stream_gen phase-increment statistic word (last ~10 Hz
    window, latched so a slow UART read is consistent).  Returns {key: value}."""
    out = {}
    for key, reg in PHASE_STATS_KEYS:
        try:
            out[key] = client.read(REGS[reg])
        except RuntimeError:
            out[key] = None
    return out


def _derive_phase_stats(s):
    """Compute count/min/max/avg/std from a read_stream_gen_phase_stats dict."""
    def u(k):
        v = s.get(k)
        return v if v is not None else None
    cnt = u("CNT")
    words = [u(k) for k in ("MIN_LO", "MIN_HI", "MAX_LO", "MAX_HI",
                            "SUM_LO", "SUM_MID", "SUM_HI",
                            "SUMSQ_LO", "SUMSQ_MID", "SUMSQ_HI", "SUMSQ_VHI")]
    if not cnt or cnt == 0 or any(w is None for w in words):
        return None
    minv = _assemble_u48(u("MIN_LO"), u("MIN_HI"))
    maxv = _assemble_u48(u("MAX_LO"), u("MAX_HI"))
    sumv = _assemble_u96(u("SUM_LO"), u("SUM_MID"), u("SUM_HI"))
    sumsq = _assemble_u128(u("SUMSQ_LO"), u("SUMSQ_MID"), u("SUMSQ_HI"), u("SUMSQ_VHI"))
    avg, std = stats_avg_std(cnt, sumv, sumsq)
    return {"count": cnt, "min": minv, "max": maxv, "avg": avg, "std": std}


def format_stream_gen_phase_stats(s, dac_clk_hz):
    """Render the ad9744_stream_gen phase-increment statistics block."""
    st = _derive_phase_stats(s)
    lines = ["-- phase-increment statistics (ad9744_stream_gen, last ~10 Hz window) --"]
    if st is None:
        lines.append("n/a (no complete window yet)")
        return "\n".join(lines)

    def to_hz(inc):
        return float(inc) * dac_clk_hz / float(2 ** 48)

    def fmt_hz(hz):
        return (f"{hz:,.0f} Hz" if hz < 1e6 else f"{hz/1e6:,.3f} MHz")

    lines.append(f"n                   : {st['count']:,} dac_clk cycles")
    lines.append(f"min                 : 0x{st['min']:012x}  ({fmt_hz(to_hz(st['min']))})")
    lines.append(f"max                 : 0x{st['max']:012x}  ({fmt_hz(to_hz(st['max']))})")
    lines.append(f"avg                 : 0x{round(st['avg']):012x}  ({fmt_hz(to_hz(st['avg']))})")
    lines.append(f"std                 : {st['std']:.6f}")
    return "\n".join(lines)


def cmd_dacphase(client):
    """Read the ad9744_stream_gen phase-increment statistics."""
    s = read_stream_gen_phase_stats(client)
    try:
        dac_clk = int(client.read(REGS["AD9744_CTRL_REGS_DAC_CLK_FREQ"]))
    except RuntimeError:
        dac_clk = 210_000_000
    print(format_stream_gen_phase_stats(s, dac_clk))


def make_client(args):
    if args.transport == "serial":
        return RegClient(args.uart, args.baud, args.timeout)
    return TcpClient(args.host, args.port, args.timeout)


# The link_stats read words, in order, keyed by a short name.
RX_STATS_KEYS = [
    ("CNT_1S", "LINK_STATS_REGS_CNT_1S"),
    ("MIN_1S_LO", "LINK_STATS_REGS_MIN_1S_LO"), ("MIN_1S_HI", "LINK_STATS_REGS_MIN_1S_HI"),
    ("MAX_1S_LO", "LINK_STATS_REGS_MAX_1S_LO"), ("MAX_1S_HI", "LINK_STATS_REGS_MAX_1S_HI"),
    ("SUM_1S_LO", "LINK_STATS_REGS_SUM_1S_LO"), ("SUM_1S_MID", "LINK_STATS_REGS_SUM_1S_MID"),
    ("SUM_1S_HI", "LINK_STATS_REGS_SUM_1S_HI"),
    ("SUMSQ_1S_LO", "LINK_STATS_REGS_SUMSQ_1S_LO"), ("SUMSQ_1S_MID", "LINK_STATS_REGS_SUMSQ_1S_MID"),
    ("SUMSQ_1S_HI", "LINK_STATS_REGS_SUMSQ_1S_HI"), ("SUMSQ_1S_VHI", "LINK_STATS_REGS_SUMSQ_1S_VHI"),
    ("CNT_CUM", "LINK_STATS_REGS_CNT_CUM"),
    ("MIN_CUM_LO", "LINK_STATS_REGS_MIN_CUM_LO"), ("MIN_CUM_HI", "LINK_STATS_REGS_MIN_CUM_HI"),
    ("MAX_CUM_LO", "LINK_STATS_REGS_MAX_CUM_LO"), ("MAX_CUM_HI", "LINK_STATS_REGS_MAX_CUM_HI"),
    ("SUM_CUM_LO", "LINK_STATS_REGS_SUM_CUM_LO"), ("SUM_CUM_MID", "LINK_STATS_REGS_SUM_CUM_MID"),
    ("SUM_CUM_HI", "LINK_STATS_REGS_SUM_CUM_HI"),
    ("SUMSQ_CUM_LO", "LINK_STATS_REGS_SUMSQ_CUM_LO"), ("SUMSQ_CUM_MID", "LINK_STATS_REGS_SUMSQ_CUM_MID"),
    ("SUMSQ_CUM_HI", "LINK_STATS_REGS_SUMSQ_CUM_HI"), ("SUMSQ_CUM_VHI", "LINK_STATS_REGS_SUMSQ_CUM_VHI"),
]


def read_rx_stats(client):
    """Read every link_stats word.  Returns {key: value} with None on a bus error.

    The cumulative window is a live counter, so reading its fields at different
    instants over the slow UART would race (avg inflated).  To read it atomically
    we first write `STATS_SNAP=1`: the FPGA latches count/min/max/sum/sum_sq on one
    clock edge, and the cumulative registers below then return that frozen snapshot.
    The last-second window is already latched at the 1-second boundary, so it is
    consistent on its own.
    """
    # Take a fresh atomic snapshot so the cumulative read below is consistent.
    try:
        client.write(REGS["LINK_STATS_REGS_SNAP"], 1)
    except RuntimeError:
        pass   # firmware without STATS_SNAP: fall back to live (racy) reads

    out = {}
    for key, reg in RX_STATS_KEYS:
        try:
            out[key] = client.read(REGS[reg])
        except RuntimeError:
            out[key] = None
    return out


def _derive_stats(s):
    """Compute avg/std (and the known min/max) from a read_rx_stats dict."""
    def u(k):  # unsigned 32-bit word
        v = s.get(k)
        return v if v is not None else None
    cnt1, cntc = u("CNT_1S"), u("CNT_CUM")
    d = {"rate_fps": cnt1}
    for win, pre in (("1s", "1S"), ("cum", "CUM")):
        cnt = u(f"CNT_{pre}")
        if cnt is None or cnt == 0:
            d[win] = None
            continue
        minv = assemble_s64(u(f"MIN_{pre}_LO"), u(f"MIN_{pre}_HI"))
        maxv = assemble_s64(u(f"MAX_{pre}_LO"), u(f"MAX_{pre}_HI"))
        sumv = assemble_s96(u(f"SUM_{pre}_LO"), u(f"SUM_{pre}_MID"), u(f"SUM_{pre}_HI"))
        sumsq = assemble_u128(u(f"SUMSQ_{pre}_LO"), u(f"SUMSQ_{pre}_MID"),
                              u(f"SUMSQ_{pre}_HI"), u(f"SUMSQ_{pre}_VHI"))
        avg, std = stats_avg_std(cnt, sumv, sumsq)
        d[win] = {"count": cnt, "min": minv, "max": maxv, "avg": avg, "std": std}
    return d


def format_rx_stats(s):
    """Render the RX statistics block given a read_rx_stats dict."""
    d = _derive_stats(s)
    lines = []
    lines.append("data rate  (last 1 s) : "
                 f"{d['rate_fps']} frame/s" if d['rate_fps'] is not None
                 else "data rate  (last 1 s) : n/a")
    for label, key in (("last second", "1s"), ("cumulative  ", "cum")):
        st = d.get(key)
        if st is None:
            lines.append(f"{label} : n/a (no samples)")
        else:
            lines.append(f"{label} : n={st['count']:,}  "
                         f"min={st['min']}  max={st['max']}  "
                         f"avg={st['avg']:.2f}  std={st['std']:.2f}")
    return "\n".join(lines)


def cmd_read(client, name):
    addr = resolve(name)
    value = client.read(addr)
    print(f"{display_name(name)} (0x{addr:02x}) = 0x{value:08x}{decode_fields(name, value)}")
    return value


def cmd_read_opt(client, name, label=None):
    """Read a register, tolerating firmware that doesn't implement it yet.

    A map self-errors on an unimplemented word; some registers below are newer
    than the currently-deployed bitstream, so a failed read prints 'n/a' instead
    of aborting the whole command.
    """
    addr = resolve(name)
    try:
        value = client.read(addr)
    except RuntimeError:
        print(f"{display_name(name)} (0x{addr:02x}) = n/a (register not in running firmware)")
        return None
    print(f"{display_name(name)} (0x{addr:02x}) = 0x{value:08x}{decode_fields(name, value)}")
    return value


def cmd_write(client, name, value_str):
    addr = resolve(name)
    value = int(value_str, 0)
    client.write(addr, value)
    print(f"wrote {display_name(name)} (0x{addr:02x}) = 0x{value & 0xFFFFFFFF:08x}")


def _gen_split48(value):
    """Parse a 48-bit value given as 'hi:lo' or as a single int -> int (masked)."""
    s = str(value).strip()
    if ":" in s:
        h, l = s.split(":", 1)
        return ((int(h, 0) & 0xFFFF) << 32) | (int(l, 0) & 0xFFFFFFFF)
    return int(s, 0) & 0xFFFFFFFFFFFF


def cmd_loop(client, hi, lo):
    """Stream a constant 48-bit value (DC mode).

    The always-on transmitter keeps streaming, so this sets the generator to DC and
    streams the value.  The TX rate is fixed by the always-on transmitter (divider
    0x10000), so it sets the RX BAUD divider to 0x10000 so the loopback link locks
    on the single wire.
    """
    hi = int(hi, 0) & 0xFFFF
    lo = int(lo, 0) & 0xFFFFFFFF
    div = 0x10000
    client.write(REGS["LINK_RX_REGS_BAUD"], div)
    client.write(REGS["LINK_GEN_REGS_CTRL"], 0x05)   # mode=DC | en
    client.write(REGS["LINK_GEN_REGS_DC_HI"], hi)
    client.write(REGS["LINK_GEN_REGS_DC_LO"], lo)
    print(f"loop 0x{hi:04x}:{lo:08x} @ baud 0x{div:05x} (~{div*336.05:,.0f} bit/s)")


def cmd_gen(client, mode, value=None, amp=None, offset=None):
    """Configure the signal generator (DC / sine).

    The TX rate is fixed by the always-on transmitter (divider 0x10000), so this
    sets the RX BAUD divider to 0x10000 to match.  For `sine`, `value` is the wanted
    frequency in Hz and `amp` (default 0x7FFFFFFF) the 48-bit signed amplitude; FREQ
    is the phase increment computed from the UART frame rate (measured clk_tx), so
    FREQ = f_sine*2^32/frame_rate.  `offset` is a 48-bit signed DC bias added to the
    sine (the output is AMPL*sin(phase) + offset); it is written to the DC register,
    so it defaults to 0 when omitted.
    """
    div = 0x10000
    client.write(REGS["LINK_RX_REGS_BAUD"], div)

    if mode == "dc":
        v = _gen_split48(value)
        client.write(REGS["LINK_GEN_REGS_CTRL"], 0x05)             # mode=DC | en
        client.write(REGS["LINK_GEN_REGS_DC_HI"], (v >> 32) & 0xFFFF)
        client.write(REGS["LINK_GEN_REGS_DC_LO"], v & 0xFFFFFFFF)
        print(f"generator: DC 0x{v:012x} @ baud 0x{div:05x} (~{div*336.05:,.0f} bit/s)")
        return

    if mode == "sine":
        freq_hz = float(value) if value is not None else 1.0
        a = _gen_split48(amp) if amp is not None else 0x7FFFFFFF
        # The CORDIC (gc_cordic_top, 32-bit) has an intrinsic gain K ~= 1.64676:
        # with x0=seed and y0=0 it outputs K*seed*sin(phase).  The host therefore
        # writes seed = amplitude/K so the waveform is amplitude*sin(phase); there
        # is no gain multiply on the FPGA datapath.  Clip to the 32-bit CORDIC range.
        seed = round(a / 1.6467602581)
        seed = max(-(2 ** 31 - 1), min(2 ** 31 - 1, seed))
        try:
            clk_tx = int(client.read(REGS["BOARD_CTRL_REGS_CLK_TX_FREQ"]))
        except RuntimeError:
            clk_tx = 0
        if clk_tx <= 0:
            clk_tx = 176_187_000   # nominal fallback (clk_tx ~176 MHz)
        # The generator emits one sample per link frame, so the payload oscillates at
        # the link frame rate.  On hardware the DAC/RF modulation is observed at TWICE
        # that rate (confirmed: `tx_gen sine <hz>` was off by exactly 2x on a scope),
        # so the effective sample rate for the phase-increment -> on-scope frequency
        # mapping is 2 * frame_rate.  Prefer the link's own measured frame rate
        # (link_stats CNT_1S) so `sine <hz>` is WYSIWYG; fall back to a formula
        # estimate when the link isn't producing a rate yet (e.g. right after reset).
        try:
            frame_rate = int(client.read(REGS["LINK_STATS_REGS_CNT_1S"])) & 0xFFFFFFFF
        except RuntimeError:
            frame_rate = 0
        if frame_rate <= 0:
            frame_period = 64 + 110 * (2 ** 19 / div)   # estimate (one sample/frame)
            frame_rate = clk_tx / frame_period
        eff_rate = frame_rate * 2.0                     # DAC modulation = 2x frame rate
        phase_inc = int(round(freq_hz * 2 ** 32 / eff_rate)) & 0xFFFFFFFF
        o = _gen_split48(offset) if offset is not None else 0
        client.write(REGS["LINK_GEN_REGS_FREQ"], phase_inc)
        client.write(REGS["LINK_GEN_REGS_AMPL_HI"], (seed >> 32) & 0xFFFF)
        client.write(REGS["LINK_GEN_REGS_AMPL_LO"], seed & 0xFFFFFFFF)
        client.write(REGS["LINK_GEN_REGS_DC_HI"], (o >> 32) & 0xFFFF)   # sine DC offset
        client.write(REGS["LINK_GEN_REGS_DC_LO"], o & 0xFFFFFFFF)
        client.write(REGS["LINK_GEN_REGS_CTRL"], 0x06)             # mode=SINE | en
        print(f"generator: SINE {freq_hz:g} Hz, amp 0x{a:012x} (x0 seed 0x{seed & 0xFFFFFFFF:08x}), "
              f"offset 0x{o & 0xFFFFFFFFFFFF:012x}, "
              f"phase_inc 0x{phase_inc:08x} @ baud 0x{div:05x}")
        return


def cmd_err(client, cls, style, rate=None):
    """Configure / arm the link error injector (TX map).

    cls   : 'flip' (corrupt a data/CRC bit -> CRC_ERR_CNT) or
            'frame' (corrupt a stop bit -> FRAME_ERR_CNT).
    style : 'shot' (single-shot, corrupt one bit of the next frame) or
            'cont' (continuous, corrupt a random bit per bit-time).
    rate  : continuous probability p/2^32 (default 0x10000 = 65536/2^32).
    """
    cls_v = 0 if cls in ("flip", "bitflip", "crc", "bit") else 1
    style_v = 0 if style in ("shot", "single", "oneshot") else 1
    rate = "0x10000" if rate is None else str(rate)
    rate_v = int(rate, 0) & 0xFFFFFFFF

    if style_v == 1:
        client.write(REGS["LINK_TX_REGS_ERR_RATE"], rate_v)
    # en=1 | class | style | (trigger=1 for single-shot so the injector arms)
    val = (1) | (cls_v << 1) | (style_v << 2) | ((1 - style_v) << 3)
    client.write(REGS["LINK_TX_REGS_ERR_CTRL"], val)

    mode = "bit-flip" if cls_v == 0 else "framing"
    kind = "single-shot" if style_v == 0 else "continuous"
    if style_v == 1:
        extra = f", rate 0x{rate_v:02x}"
    else:
        # The always-on transmitter anchors single-shot on the transmitter's first
        # busy rising edge, so it only fires if armed before the stream starts.
        extra = " (single-shot arms only at stream start; use 'cont' for the running link)"
    print(f"error injection: class={mode}, style={kind}, en=1{extra}")


def cmd_stats(client):
    rx = client.read(REGS["LINK_RX_REGS_FRAME_RX_CNT"])
    cerr = client.read(REGS["LINK_RX_REGS_CRC_ERR_CNT"])
    ferr = client.read(REGS["LINK_RX_REGS_FRAME_ERR_CNT"])
    st_tx = client.read(REGS["LINK_TX_REGS_STATUS"])
    st_rx = client.read(REGS["LINK_RX_REGS_STATUS"])
    print(f"frames rx             : {rx}")
    print(f"CRC errors            : {cerr}")
    print(f"frame errors          : {ferr}")
    try:
        es = client.read(REGS["LINK_TX_REGS_ERR_STAT"])
        inj_done = (es >> 31) & 1
        inj_cnt = es & 0xFFFFFF
        print(f"injections (ERR_STAT) : {inj_cnt}  done={inj_done}")
    except RuntimeError:
        print("injections (ERR_STAT) : n/a (register not in running firmware)")
    print(f"tx status (0x{st_tx:08x}):{decode_fields('STATUS_TX', st_tx)}")
    print(f"rx status (0x{st_rx:08x}):{decode_fields('STATUS_RX', st_rx)}")
    try:
        rseq = client.read(REGS["LINK_RX_REGS_RX_SEQ"])
        print(f"last rx seq           : {rseq} (0x{rseq:04x})")
    except RuntimeError:
        print("last rx seq           : n/a (register not in running firmware)")
    try:
        lost = client.read(REGS["LINK_RX_REGS_LOST_CNT"])
        print(f"lost frames (LOST_CNT): {lost}")
    except RuntimeError:
        print("lost frames (LOST_CNT): n/a (register not in running firmware)")
    try:
        freq_tx = int(client.read(REGS["BOARD_CTRL_REGS_CLK_TX_FREQ"]))
        freq_rx = int(client.read(REGS["BOARD_CTRL_REGS_CLK_RX_FREQ"]))
        print(f"clk_tx frequency       : {freq_tx} Hz  ({freq_tx/1e6:.3f} MHz)")
        print(f"clk_rx frequency       : {freq_rx} Hz  ({freq_rx/1e6:.3f} MHz)")
    except RuntimeError:
        print("clk_tx/clk_rx frequency : n/a (registers not in running firmware)")
    print("-- data statistics (link_stats_regs) --------------------------")
    print(format_rx_stats(read_rx_stats(client)))


def cmd_freq(client):
    """Read the measured clk_tx / clk_rx frequencies (vs sys_clk, in Hz)."""
    fa = int(client.read(REGS["BOARD_CTRL_REGS_CLK_TX_FREQ"]))
    fb = int(client.read(REGS["BOARD_CTRL_REGS_CLK_RX_FREQ"]))
    print(f"clk_tx : {fa} Hz  ({fa/1e6:.3f} MHz)")
    print(f"clk_rx : {fb} Hz  ({fb/1e6:.3f} MHz)")


def cmd_dump(client):
    # Read and print every register, grouped by map (REGS preserves the module
    # definition order).  Registers added after the current bitstream may read as
    # a bus error, so read them tolerantly.
    for name in REGS:
        cmd_read_opt(client, name)


def build_arg_parser():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--transport", choices=("tcp", "serial"), default="tcp",
                   help="register-access transport (default: tcp)")
    p.add_argument("--host", default=default_host(),
                   help="regio_server host for the TCP transport (default from config.yml rpi_host)")
    p.add_argument("--port", type=int, default=4000,
                   help="regio_server TCP port (default: 4000)")
    p.add_argument("--uart", default="/dev/ttyUSB1",
                   help="UART device for the serial transport (default: /dev/ttyUSB1)")
    p.add_argument("--baud", type=int, default=115200,
                   help="baud rate for the serial transport (default: 115200)")
    p.add_argument("--timeout", type=float, default=5.0,
                   help="connection/read timeout in seconds (default: 5.0)")
    sub = p.add_subparsers(dest="cmd")

    pr = sub.add_parser("read", help="read a register and print its value")
    pr.add_argument("reg", help="register name (e.g. IDENT, LINK_TX_REGS_ERR_CTRL) or byte address (e.g. 0x08)")

    pw = sub.add_parser("write", help="write a register")
    pw.add_argument("reg", help="register name (e.g. LINK_GEN_REGS_CTRL) or byte address")
    pw.add_argument("value", help="value to write (auto base, e.g. 0x07 or 7)")

    pl = sub.add_parser("loop", help="stream a constant payload (DC mode)")
    pl.add_argument("hi", help="payload[47:32] (16-bit)")
    pl.add_argument("lo", help="payload[31:0] (32-bit)")

    pst = sub.add_parser("stats", help="print rx/tx statistics")
    sub.add_parser("dump", help="read and print every register")
    sub.add_parser("freq", help="print measured clk_tx / clk_rx frequencies vs sys_clk (Hz)")
    sub.add_parser("dacphase", help="print ad9744_stream_gen phase-increment statistics (min/max/avg/std)")

    pg = sub.add_parser("gen", help="configure the signal generator (DC / sine)")
    pg.add_argument("mode", choices=("dc", "sine"),
                    help="dc <value> | sine <hz>")
    pg.add_argument("value", nargs="?", help="'dc': 48-bit level (hi:lo or int); 'sine': frequency in Hz")
    pg.add_argument("--amp", help="sine amplitude (48-bit, e.g. 0x7FFFFFFF; default 0x7FFFFFFF)")
    pg.add_argument("--offset", help="sine DC offset (48-bit signed; default 0)")
    pe = sub.add_parser("err", help="configure/arm the link error injector")
    pe.add_argument("class_", choices=("flip", "frame"),
                    help="error class: flip (data/CRC bit) or frame (stop bit)")
    pe.add_argument("style", choices=("shot", "cont"),
                    help="style: single-shot (corrupt one bit of the next frame) or continuous")
    pe.add_argument("--rate", help="continuous probability p/2^32 (default 0x10000 = 65536/2^32)")
    return p


def main(argv=None):
    args = build_arg_parser().parse_args(argv)

    if args.cmd in ("read", "write"):
        resolve(args.reg)
        if args.cmd == "write":
            int(args.value, 0)
    if args.cmd == "loop":
        int(args.hi, 0)
        int(args.lo, 0)

    client = make_client(args)
    try:
        if args.cmd == "read":
            cmd_read(client, args.reg)
        elif args.cmd == "write":
            cmd_write(client, args.reg, args.value)
        elif args.cmd == "loop":
            cmd_loop(client, args.hi, args.lo)
        elif args.cmd == "gen":
            cmd_gen(client, args.mode, getattr(args, "value", None),
                    getattr(args, "amp", None), getattr(args, "offset", None))
        elif args.cmd == "stats":
            cmd_stats(client)
        elif args.cmd == "dump":
            cmd_dump(client)
        elif args.cmd == "freq":
            cmd_freq(client)
        elif args.cmd == "dacphase":
            cmd_dacphase(client)
        elif args.cmd == "err":
            cmd_err(client, args.class_, args.style, getattr(args, "rate", None))
        else:
            print(__doc__)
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

#!/usr/bin/env python3
"""Program the ADF4351 PLL on the AD9744-FMC-EBZ DAC mezzanine.

Reads a YAML configuration of the six ADF4351 32-bit register words (R0..R5)
and programs them over the FPGA's ADF4351 3-wire SPI serializer, in the
datasheet-mandated order **R5 -> R4 -> R3 -> R2 -> R1 -> R0**.

The ADF4351 is programmed through two registers in the AD9744 DAC controller
map (ad9744_ctrl_regs, base 0x240):

  SPI_DATA  (0x258)  -- the 32-bit register word (register address in low bits)
  SPI_GO    (0x25C)  -- write 1 to shift SPI_DATA out MSB-first (autoclear pulse)
  STATUS    (0x264)  -- bit1 spi_busy; polled so consecutive transactions never
                       overlap on the single SPI wire
  DAC_CLK_FREQ (0x260) -- measured ADF4351 output (dac_clk) frequency in Hz

This tool does **not** compute the register values (the register map is set by
the YAML file).  It is a faithful word-writer: it validates nothing about the
intended frequency, only that the words are in range and (optionally) that the
low 3 bits of each word agree with its register index.  The values in the
sample config (software/host/tools/adf4351.yml) are an example for a 210 MHz DAC
clock from a 10 MHz reference and MUST be re-checked against your on-board
reference, loop filter and output level before use.

Transport (mirrors mbf_serial_nco_client.py):
  * TCP to a regio_server on the Raspberry Pi (the default), or
  * directly over the USB UART (--transport serial --uart /dev/ttyUSB1).

Examples:
    .venv/bin/python adf4351_prog.py show  --config adf4351.yml
    .venv/bin/python adf4351_prog.py program --config adf4351.yml
    .venv/bin/python adf4351_prog.py status
"""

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

from regio_lib import RegClient            # serial transport
from regio_client import TcpClient         # TCP transport (sibling, lib/)
from host_config import default_host

try:
    import ad9744_ctrl_regs as _rm
except ImportError:
    sys.exit(
        "AD9744 controller register-map constants not found.  Run "
        "scripts/gen_regmap.sh (requires cheby) to generate "
        "software/generated/ad9744_ctrl_regs.py from rtl/ad9744/ad9744_ctrl_regs.cheby, "
        "then retry."
    )

# --- ADF4351 register word / SPI programmer addresses (ad9744_ctrl_regs) ------- #
REG_BASE = 0x240
SPI_DATA = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_SPI_DATA
SPI_GO = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_SPI_GO
STATUS = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_STATUS
DAC_CLK_FREQ = REG_BASE + _rm.ADDR_AD9744_CTRL_REGS_DAC_CLK_FREQ
SPI_BUSY_BIT = 1 << _rm.AD9744_CTRL_REGS_STATUS_SPI_BUSY_OFFSET

# Datasheet programming order: R5 down to R0.
PROGRAM_ORDER = (5, 4, 3, 2, 1, 0)

# How long to wait for an SPI transaction to clear spi_busy.
BUSY_TIMEOUT_S = 3.0


def load_registers(config_path):
    """Load the six ADF4351 register words from a YAML file -> {index: word}.

    Keys are 'R0'..'R5' (case-insensitive) in the top-level `registers:` map.
    Any of the six missing from the file defaults to 0x00000000 (with a warning),
    so a full programming pass always writes the complete R5..R0 set.  Words are
    parsed with int(x, 0), so 0x... / decimal / octal all work.
    """
    # Imported lazily so `--help` / `status` work without PyYAML installed.
    try:
        import yaml
    except ImportError:  # pragma: no cover
        raise ValueError(
            "PyYAML is required to read the .yml config.  The project venv has it: "
            "run with ./.venv/bin/python (from the repo root) or 'pip install pyyaml'."
        )
    with open(config_path, "r", encoding="utf-8") as fh:
        try:
            doc = yaml.safe_load(fh)
        except yaml.YAMLError as exc:
            raise ValueError(f"invalid YAML in {config_path}: {exc}") from exc

    if not isinstance(doc, dict) or "registers" not in doc:
        raise ValueError(
            f"{config_path}: expected a top-level 'registers:' map of R0..R5"
        )
    raw = doc["registers"]
    if not isinstance(raw, dict):
        raise ValueError(f"{config_path}: 'registers:' must be a map, e.g. {{R0: 0x..., ...}}")

    regs = {}
    for idx in PROGRAM_ORDER:
        key = f"R{idx}"
        val = None
        # Accept 'R0'..'R5' case-insensitively.
        for k, v in raw.items():
            if str(k).strip().upper() == key:
                val = v
                break
        if val is None:
            print(f"warning: {key} not set in config; using 0x00000000", file=sys.stderr)
            word = 0x0
        else:
            try:
                word = int(str(val), 0)
            except ValueError:
                raise ValueError(f"{key} is not a valid integer: {val!r}")
            if not (0 <= word <= 0xFFFFFFFF):
                raise ValueError(f"{key} out of 32-bit range: 0x{word:x}")
        regs[idx] = word

    return regs


def check_address_bits(regs):
    """Warn (non-fatal) if a word's low 3 bits disagree with its register index."""
    for idx, word in regs.items():
        if (word & 0x7) != idx:
            print(
                f"warning: R{idx} low 3 bits = 0x{word & 0x7:x} (expected 0x{idx:x}); "
                "the register address is encoded in the low bits",
                file=sys.stderr,
            )


def program_registers(client, regs, verbose=True):
    """Write the six words in R5..R0 order over the SPI_DATA/SPI_GO pair.

    Between registers it polls STATUS.spi_busy so a new transaction never starts
    while the previous one is still shifting the wire.  Returns the words in the
    order they were written (dict {index: word}).
    """
    order = PROGRAM_ORDER
    for idx in order:
        word = regs[idx]
        if verbose:
            print(f"-> R{idx} = 0x{word:08x}", flush=True)
        client.write(SPI_DATA, word)
        client.write(SPI_GO, 1)
        _wait_spi_idle(client, idx)
    return {i: regs[i] for i in order}


def _wait_spi_idle(client, idx):
    """Wait until STATUS.spi_busy clears (transaction + LE latch pulse done)."""
    deadline = time.monotonic() + BUSY_TIMEOUT_S
    while time.monotonic() < deadline:
        if not (client.read(STATUS) & SPI_BUSY_BIT):
            return
        time.sleep(0.005)
    raise RuntimeError(
        f"ADF4351 SPI did not complete for R{idx} (spi_busy stuck high after "
        f"{BUSY_TIMEOUT_S:.1f}s)"
    )


def make_client(args):
    if args.transport == "serial":
        return RegClient(args.uart, args.baud, args.timeout)
    return TcpClient(args.host, args.port, args.timeout)


def cmd_show(args):
    regs = load_registers(args.config)
    check_address_bits(regs)
    print("ADF4351 register words (program order R5 -> R0):")
    for idx in PROGRAM_ORDER:
        print(f"  R{idx} = 0x{regs[idx]:08x}")
    return 0


def cmd_program(args):
    regs = load_registers(args.config)
    check_address_bits(regs)
    client = make_client(args)
    try:
        print(f"programming ADF4351 over {'TCP ' + args.host if args.transport == 'tcp' else args.uart} "
              f"(SPI_DATA 0x{SPI_DATA:x}, SPI_GO 0x{SPI_GO:x})", flush=True)
        program_registers(client, regs)
        print("done: 6 registers written in R5 -> R0 order")
    finally:
        client.close()
    return 0


def cmd_status(args):
    client = make_client(args)
    try:
        st = client.read(STATUS)
        spi_busy = bool(st & SPI_BUSY_BIT)
        stream_active = bool(st & 1)
        print(f"STATUS (0x{st:08x}): stream_active={int(stream_active)}  "
              f"spi_busy={int(spi_busy)}")
        try:
            freq = client.read(DAC_CLK_FREQ)
            print(f"DAC_CLK_FREQ : {freq} Hz  ({freq/1e6:.3f} MHz)")
            print("(note: the frequency counter samples ~16 times/s, so this reflects "
                  "the last completed window after programming)")
        except RuntimeError as exc:
            print(f"DAC_CLK_FREQ : n/a ({exc})")
    finally:
        client.close()
    return 0


def build_arg_parser():
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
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

    pshow = sub.add_parser("show", help="print the register words (program order), no I/O")
    pshow.add_argument("--config", required=True, help="YAML config file with the R0..R5 words")

    pprog = sub.add_parser("program", help="write the six words R5..R0 to the ADF4351")
    pprog.add_argument("--config", required=True, help="YAML config file with the R0..R5 words")

    pstat = sub.add_parser("status", help="read STATUS (spi_busy) and DAC_CLK_FREQ")
    return p


def main(argv=None):
    args = build_arg_parser().parse_args(argv)
    try:
        if args.cmd == "show":
            return cmd_show(args)
        if args.cmd == "program":
            return cmd_program(args)
        if args.cmd == "status":
            return cmd_status(args)
        print(__doc__)
        return 0
    except SystemExit:
        raise
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

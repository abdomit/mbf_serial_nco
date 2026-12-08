#!/usr/bin/env bash
# gen_regmap.sh : generate the Cheby register-map RTL and Python constants modules.
#
# Each register-map module lives in its own directory under rtl/ (the same
# self-contained layout used by kc705_serial).  The source of truth is the
# per-module *.cheby file, and the generated Wishbone slave .vhd lands next to
# it, so a module folder holds both the spec and its generated RTL:
#   rtl/mbf_serial_nco_sys/mbf_serial_nco_sys_regs.cheby -> rtl/mbf_serial_nco_sys/mbf_serial_nco_sys_regs.vhd
#   rtl/link_tx/link_tx_regs.cheby   -> rtl/link_tx/link_tx_regs.vhd
#   rtl/link_rx/link_rx_regs.cheby   -> rtl/link_rx/link_rx_regs.vhd
#   rtl/link_stats/link_stats_regs.cheby -> rtl/link_stats/link_stats_regs.vhd
#   rtl/link_gen/link_gen_regs.cheby  -> rtl/link_gen/link_gen_regs.vhd
# The Python constants module for every map is written to software/generated/
# (the shared home for host-side constants): <name>.py.
#
# Run this before hdlmake + make and before using software/host/mbf_serial_nco_client.py
# (see README/AGENTS).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# cheby is resolved from $CHEBY if set, else from the repo-local .venv.
# The project venv (created by `make setup`) is the only supported source;
# no machine-specific home directory is consulted.
CHEBY="${CHEBY:-$REPO_ROOT/.venv/bin/cheby}"

HDR_DIR="$REPO_ROOT/software/generated"

# Per-module RTL directories (the generated .vhd lives next to the .cheby source).
SYS_DIR="$REPO_ROOT/rtl/mbf_serial_nco_sys"
TX_DIR="$REPO_ROOT/rtl/link_tx"
RX_DIR="$REPO_ROOT/rtl/link_rx"
STATS_DIR="$REPO_ROOT/rtl/link_stats"
GEN_DIR="$REPO_ROOT/rtl/link_gen"
ADC_DIR="$REPO_ROOT/rtl/ad9744"
BOARD_DIR="$REPO_ROOT/rtl/board_ctrl"

if ! command -v "$CHEBY" >/dev/null 2>&1; then
    echo "error: cheby not found at ${CHEBY}" >&2
    echo "install it into the project venv with 'make setup' (or set CHEBY=...)" >&2
    exit 1
fi

mkdir -p "$HDR_DIR" "$SYS_DIR" "$TX_DIR" "$RX_DIR" "$STATS_DIR" "$GEN_DIR" "$ADC_DIR" "$BOARD_DIR"

generate() {
    local base="$1"          # output base name = Cheby map name (e.g. link_tx_regs)
    local mapfile="$2"       # .cheby source basename (usually == base)
    local dir="${3}"         # module dir: holds both the .cheby source and the .vhd
    local src="$dir/${mapfile}.cheby"
    echo "==> generating ${base} from ${src#${REPO_ROOT}/}"
    "$CHEBY" --hdl vhdl --gen-hdl "$dir/${base}.vhd" -i "$src"
    "$CHEBY" --gen-consts "$HDR_DIR/${base}.py" --consts-style python -i "$src"
}

generate mbf_serial_nco_sys_regs       mbf_serial_nco_sys_regs       "$SYS_DIR"
generate link_tx_regs             link_tx_regs             "$TX_DIR"
generate link_rx_regs             link_rx_regs             "$RX_DIR"
generate link_stats_regs          link_stats_regs          "$STATS_DIR"
generate link_gen_regs            link_gen_regs            "$GEN_DIR"
generate ad9744_ctrl_regs         ad9744_ctrl_regs         "$ADC_DIR"
generate ad9744_stream_gen_regs   ad9744_stream_gen_regs   "$ADC_DIR"
generate board_ctrl_regs          board_ctrl_regs          "$BOARD_DIR"

echo "Generated:"
echo "  $SYS_DIR/mbf_serial_nco_sys_regs.vhd"
echo "  $HDR_DIR/mbf_serial_nco_sys_regs.py"
echo "  $TX_DIR/link_tx_regs.vhd"
echo "  $HDR_DIR/link_tx_regs.py"
echo "  $RX_DIR/link_rx_regs.vhd"
echo "  $HDR_DIR/link_rx_regs.py"
echo "  $STATS_DIR/link_stats_regs.vhd"
echo "  $HDR_DIR/link_stats_regs.py"
echo "  $GEN_DIR/link_gen_regs.vhd"
echo "  $HDR_DIR/link_gen_regs.py"
echo "  $ADC_DIR/ad9744_ctrl_regs.vhd"
echo "  $HDR_DIR/ad9744_ctrl_regs.py"
echo "  $ADC_DIR/ad9744_stream_gen_regs.vhd"
echo "  $HDR_DIR/ad9744_stream_gen_regs.py"
echo "  $BOARD_DIR/board_ctrl_regs.vhd"
echo "  $HDR_DIR/board_ctrl_regs.py"

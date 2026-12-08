#!/bin/bash
# program_fpga.sh — stream the bitstream over TCP to the Raspberry Pi's socat
# listener (software/target/fpga_prog_server.sh), which programs the FPGA into SRAM
# via openFPGALoader.
#
# The TCP transfer is done by fpga_prog_client.py in the sibling lib/ directory
# (stdlib socket, no socat needed on this host).
#
# Optional env overrides:
#   FPGA_HOST   (default from config.yml at the repo root via host_config.py)
#   FPGA_PORT   (default 4001)
#   BITSTREAM   (default syn/vivado/mbf_serial_nco.runs/impl_1/mbf_serial_nco_top.bit)
#
# After programming, the SRAM-configured fabric needs time to come up before its
# UART register interface is ready.  This script waits the mandatory 20 s after
# a successful program so that a caller which immediately tries to communicate
# with the FPGA (e.g. `make program` followed by `mbf_serial_nco_client.py ...`) does
# not connect too early.  (Measured on hardware: the register interface answered
# at ~17 s after programming, so 10 s was not enough.)
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)   # software/host/tools -> repo root

HOST="${FPGA_HOST:-$(python3 "$REPO_ROOT/software/host/lib/host_config.py" host)}"
PORT="${FPGA_PORT:-4001}"
BITFNAME="${BITSTREAM:-$REPO_ROOT/syn/vivado/mbf_serial_nco.runs/impl_1/mbf_serial_nco_top.bit}"

if [ -z "$HOST" ]; then
  echo "error: FPGA_HOST is empty; set FPGA_HOST or set rpi_host in $REPO_ROOT/config.yml" >&2
  exit 1
fi

# Resolve a relative BITSTREAM against the repo root so callers can pass short paths.
case "$BITFNAME" in
  /*) ;;
  *)  BITFNAME="$REPO_ROOT/$BITFNAME" ;;
esac

echo "sending $BITFNAME -> $HOST:$PORT (SRAM)" >&2
python3 "$SCRIPT_DIR/../lib/fpga_prog_client.py" \
  "$BITFNAME" --host "$HOST" --port "$PORT"

# Mandatory 20 s settle after SRAM programming before the FPGA is ready to
# communicate over the UART register interface.  `set -e` ensures this only runs
# on a successful program (the client aborts the script on any failure).
echo "programmed; waiting 20 s for the FPGA to come up before communication..." >&2
sleep 20

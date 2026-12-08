#!/usr/bin/env bash
# fpga_prog_server.sh — receive a bitstream over TCP and program the KC705 FPGA
# (XC7K325T-2FFG900C) into SRAM
# (volatile) with openFPGALoader.  Server side, run on the Raspberry Pi
# that owns the FTDI/JTAG cable.  No SSH, no custom server process: socat hands
# the TCP stream onto a small worker that buffers it to a file and calls
# openFPGALoader.
#
#   Port 4001 : SRAM (volatile)  -> openFPGALoader (SRAM is the default; no -f)
#
# Runs forever: `socat` with `fork` accepts one bitstream connection at a time,
# and the while-loop restarts the listener if it ever dies, so a new bitstream
# can be sent again after each reconfiguration.
#
# WHY NOT `socat EXEC:'openFPGALoader ...'` (stdin pipe)?
#   The old server piped the raw stream straight into openFPGALoader's stdin.
#   openFPGALoader's Xilinx flow parses a .bit more than once and, because a
#   non-seekable pipe can only be consumed once, the later parse aborts with
#       BitParser: Bound check failure. Can't read Field 1 length
#       BitParser: parseHeader failed
#   We therefore buffer to a temp file first via fpga_program_helper.sh.
#
# Assumes on the Pi:
#   - socat
#   - openFPGALoader (override path with FPGA_LOADER, default matches the old
#     program_fpga.sh path)
#   - this script and fpga_program_helper.sh in the same directory
#
# Usage:
#   FPGA_LOADER=/path/to/openFPGALoader BIND=127.0.0.1 ./fpga_prog_server.sh
#        (default, legacy cable+part mode: -c digilent --fpga-part xc7k325tffg900)
#   BOARD=<profile> ./fpga_prog_server.sh  # board mode: openFPGALoader -b <profile>
#
# Side notes:
#   - fpga_program_helper.sh reads the whole bitstream from stdin into a temp
#     .bit file, then runs openFPGALoader on that file (seekable).  Its stdout
#     (openFPGALoader stdout+stderr merged) is relayed back over the socket so
#     the client sees progress; its own stderr stays on the Pi console.
set -u                    # NOT -e: a dying listener must not kill the loop

FPGA_LOADER="${FPGA_LOADER:-/home/pi/openFPGALoader/build/openFPGALoader}"
BIND="${BIND:-0.0.0.0}"
PORT=4001

CABLE=digilent
PART=xc7k325tffg900
BOARD="${BOARD:-}"   # empty = legacy `-c $CABLE --fpga-part $PART` (default, KC705);
                     # set BOARD=<openFPGALoader board profile> to use `-b <profile>`
export CABLE PART BOARD FPGA_LOADER

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$SCRIPT_DIR/fpga_program_helper.sh"

trap 'exit 0' INT TERM

echo "fpgaprog: sram bitstream listen on :$PORT, bind=$BIND (forever)" >&2
echo "fpgaprog: openFPGALoader = $FPGA_LOADER" >&2
echo "fpgaprog: board mode BOARD=${BOARD:-<unset>} (openFPGALoader -b ${BOARD:-\"$CABLE\"})" >&2
echo "fpgaprog: worker = $HELPER" >&2

while true; do
  socat "TCP4-LISTEN:$PORT,reuseaddr,fork,bind=$BIND" "EXEC:$HELPER" \
    || echo "fpgaprog: socat exited (rc=$?); restarting in 1s" >&2
  sleep 1
done

#!/usr/bin/env bash
# fpga_program_helper.sh -- per-connection worker for fpga_prog_server.sh.
#
# Reads the incoming bitstream from stdin, buffers it to a temp file, then
# programs the KC705 FPGA (XC7K325T-2FFG900C) into SRAM
# (volatile) with openFPGALoader.
#
# WHY BUFFER TO A FILE (do NOT pipe stdin straight into openFPGALoader)?
#   openFPGALoader's Xilinx flow parses the .bit more than once (header/part
#   detection, then the load).  A .bit delivered over a non-seekable stdin pipe
#   can only be consumed once, so the later parse sees an empty buffer and
#   aborts with:
#       BitParser: Bound check failure. Can't read Field 1 length
#       BitParser: parseHeader failed
#   Buffering the stream to a real (seekable) file makes every parse work. That
#   is exactly the difference vs. a direct `openFPGALoader <file>` run, which is
#   why manual programming works but the socat/stdin path did not.
#
# Env (exported by fpga_prog_server.sh; defaults shown):
#   FPGA_LOADER  path to openFPGALoader
#   BOARD        openFPGALoader board profile.  Default empty = legacy `-c $CABLE`
#                --fpga-part $PART` cable mode (the KC705).  Set BOARD=<profile> to use
#                board mode `openFPGALoader -b <profile>`, which applies the correct
#                FT2232 JTAG channel + pin mapping for boards that need it (a bare
#                `-c digilent` can drive the wrong channel and fail with "TDO is stuck at 0").
#   CABLE        legacy jtag cable (default digilent; used only when BOARD="")
#   PART         legacy fpga part  (default xc7k325tffg900; used only when BOARD="")
#   WORKDIR      temp dir     (default ${TMPDIR:-/tmp})
#
# stdout is relayed back to the client (openFPGALoader's stdout+stderr are
# merged, then a terminal sentinel line reports the real result).  stderr that
# is NOT openFPGALoader's (e.g. this script's own errors) lands on the Pi
# console via socat.
set -u

: "${CABLE:=digilent}"
: "${PART:=xc7k325tffg900}"
: "${BOARD:=}"
: "${FPGA_LOADER:=/home/pi/openFPGALoader/build/openFPGALoader}"
: "${WORKDIR:=${TMPDIR:-/tmp}}"

bitfile="$(mktemp "$WORKDIR/mbf_serial_nco.XXXXXX.bit")" || {
    printf '__PROGRAM_FAIL__\n'
    exit 1
}

# ALWAYS delete the temp bitstream file, no matter how this script ends.  A
# bare `rm` at the end is not enough: if this worker is killed (client drop,
# server stop, SIGTERM/SIGHUP) the file leaks into $WORKDIR on every interrupted
# run.  EXIT covers every normal/failed exit; trapping the signals and re-entering
# `exit 1` guarantees the EXIT trap still fires when the worker is killed.
trap 'rm -f -- "$bitfile"' EXIT
trap 'exit 1' HUP INT TERM
rc=1

# Consume the whole incoming stream into a seekable file.
if ! cat > "$bitfile"; then
    printf '__PROGRAM_FAIL__\n'
    exit 1
fi

# Program SRAM from the file.  Merge openFPGALoader's stderr into stdout so the
# client sees its diagnostics/progress; the helper's own stderr still goes to the
# Pi console.
#
# Legacy cable mode by default (BOARD unset -> the KC705): `openFPGALoader -c $CABLE
# --fpga-part $PART`.  Setting BOARD=<profile> switches to board mode `openFPGALoader -b
# $BOARD` for boards that are a named openFPGALoader profile.
if [ -n "$BOARD" ]; then
    "$FPGA_LOADER" -b "$BOARD" "$bitfile" 2>&1
else
    "$FPGA_LOADER" -c "$CABLE" --fpga-part "$PART" "$bitfile" 2>&1
fi
rc=$?

if [ "$rc" -eq 0 ]; then
    printf '__PROGRAM_OK__\n'
else
    printf '__PROGRAM_FAIL__\n'
fi
exit "$rc"

# hdlmake manifest for the subset of the Colibri VHDL library used by this
# project (cc_fifo + synchro_pulse + frequency_counter, plus their deps).
#
# NOTE: upstream Colibri ships a FuseSoC `colibri.core` but no hdlmake
# `Manifest.py`.  Rather than modifying the vendored submodule, this project
# holds the manifest here and compiles the upstream sources into a dedicated
# `colibri` library as VHDL-2008 (the rest of our logic is in `work`, also
# VHDL-2008 - see rtl/Manifest.py).  The Colibri submodule is kept unmodified.
#
# The file paths below are relative to this manifest (rtl/colibri/) and point at
# the unmodified sources in ip-cores/colibri.  Keep this list in dependency
# order (packages before entities, dependents after their dependencies).
library = "colibri"
vhdl_standard = "2008"

files = [
    # Common packages
    "../../ip-cores/colibri/src/common/utils.vhdl",        # package utils (log2ceil, maximum, div_ceil)
    "../../ip-cores/colibri/src/common/encoders.vhdl",     # package encoders (bin2gray, gray2bin, ...)
    "../../ip-cores/colibri/src/common/types.vhdl",        # package types (uns_array_t, ...)
    # Synchronizers
    "../../ip-cores/colibri/src/common/synchro.vhdl",      # colibri.synchro
    "../../ip-cores/colibri/src/common/synchro_reset.vhdl",# colibri.synchro_reset
    "../../ip-cores/colibri/src/common/synchro_pulse.vhdl",# colibri.synchro_pulse
    # Simple counter (used by frequency_counter and colibri.synchro/handshake
    # callers; depends on utils)
    "../../ip-cores/colibri/src/common/counter.vhdl",      # colibri.counter
    # Gearbox: only referenced inside cc_fifo's mixed-width generate blocks
    # (not elaborated for equal input/output widths), but listed so the hdlmake
    # hierarchy parser resolves the `entity colibri.gearbox` references.
    "../../ip-cores/colibri/src/comms/gearbox.vhdl",
    # FIFO
    "../../ip-cores/colibri/src/memory/cc_fifo.vhdl",      # colibri.cc_fifo
    # Frequency counter: measures clk_tx / clk_rx against sys_clk (uses counter,
    # synchro_pulse, types, utils).
    "../../ip-cores/colibri/src/misc/frequency_counter.vhdl", # colibri.frequency_counter
]

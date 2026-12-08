# hdlmake module manifest: RTL sources for the mbf_serial_nco design.
# Listed in dependency order (leaf / reusable primitives first).
#
# The design's own RTL is compiled as VHDL-2008: frequency_measure declares a
# colibri.types.uns_array_t signal (an unbounded-array-of-unbounded-array type),
# so `work` must be 2008.  general-cores (a separate module) is unaffected.
library = "work"
vhdl_standard = "2008"
#
# Designer note: the generic, portable blocks (crc16_ccitt, uart_frame_tx,
# uart_frame_rx) have no vendor primitive or IP dependency and can be copied
# into another project as-is.
files = [
    # Board-config package, generated from config.yml by scripts/gen_board_config.sh
    # (gitignored).  Provides C_FREQ_RF, referenced by the top-level / stream-gen
    # generic defaults, so it must be compiled first into the work library.
    "board_config_pkg.vhd",

    # Build-info package, generated from the git state by scripts/gen_build_info.sh
    # (gitignored).  Provides C_GIT_SHA / C_GIT_DIRTY (the source commit + dirty
    # flag), read by the mbf_serial_nco_sys register wrapper; compiled first into
    # the work library like board_config_pkg.
    "build_info_pkg.vhd",

    # UART access (reused general-cores Wishbone bridge for the terminal)
    "uart/uart_reg_bridge.vhd",
    "uart/uart_bridge.vhd",

    # Reusable generic primitive
    "crc/crc16_ccitt.vhd",        # CRC-16/CCITT bit-serial LFSR

    # Single-wire UART frame link (byte-framed payload + CRC-16/CCITT); the
    # low-level UART primitives come from the general-cores submodule.  Each of
    # the TX / RX register modules is self-contained: uart_frame_tx / uart_frame_rx
    # own their register slave, their sys<->clk crossing AND the frame datapath.
    # Frame transmitter.  `tune_pll_serial_tx/uart_frame_tx.vhd` is the folder-
    # sourced simplified, always-on, single-clock serializer (instantiated as the
    # datapath child by the link_tx register wrapper below).  `link_tx/uart_frame_tx_wrapper.vhd`
    # is the register wrapper (link_tx_regs + CDC + error injector) that instantiates
    # the child; both are compiled into the `work` library in this order.
    "tune_pll_serial_tx/uart_frame_tx.vhd",
    "link_tx/uart_frame_tx_wrapper.vhd",
    "link_rx/uart_frame_rx.vhd",
    "link_tx/error_inject.vhd",  # link error injector (inside the TX module, on the line out)

    # Board clocking (two MMCMs -> two uncorrelated ~176.19 MHz clocks)
    "clocking.vhd",

    # UART-facing register maps (Cheby-generated) + their self-contained
    # wrappers.  The generated *_regs.vhd files are produced by
    # scripts/gen_regmap.sh (run that before hdlmake; the generated tree is
    # gitignored).  Each map is a crossbar slave (sys_clk); the wrappers pull in
    # the counter / status logic the passive Cheby RMM cannot hold.
    "mbf_serial_nco_sys/mbf_serial_nco_sys_regs.vhd",
    "mbf_serial_nco_sys/mbf_serial_nco_sys_regs_wrapper.vhd",
    "link_tx/link_tx_regs.vhd",
    "link_rx/link_rx_regs.vhd",
    "link_stats/link_stats_regs.vhd",
    "link_stats/link_stats.vhd",  # RX data statistics (avgs/min/max/std, last-second + cumulative)

    # Signal generator (TX source) : owns its register map + its clk_tx waveform
    # datapath, and feeds uart_frame_tx.data_i/data_valid_i (clk_tx, back-pressured).
    "link_gen/link_gen_regs.vhd",
    "link_gen/signal_gen.vhd",

    # AD9744 DAC board controller + its dac_clk stream-data generator.  The
    # generator is the stream source (like signal_gen but continuous, in the
    # dac_clk domain, so it can run up to the DAC clock) and drives the
    # controller's dac_clk valid-only stream; the controller writes the 14-bit
    # bus 1:1 (no CDC FIFO - same clock), reports data rate / mean and programs
    # the ADF4351 over SPI.
    "ad9744/ad9744_ctrl_regs.vhd",
    "ad9744/ad9744_ctrl.vhd",
    "ad9744/ad9744_stream_gen_regs.vhd",
    "ad9744/ad9744_stream_gen.vhd",

    # One-shot Wishbone init master: a table-driven boot-time initialisation
    # (e.g. program the ADF4351 DAC clock and apply the dac_clk/data-delay).
    # Generic + reusable: add any number of (addr, data) register writes to
    # G_WRITES to initialise more of the design at power-up.
    "sys_init/sys_init_pkg.vhd",  # t_wb_write / t_wb_write_array (the init table)
    "sys_init/sys_init.vhd",      # generic Wishbone master walking the table

    # Structural top-level helpers (each encapsulates one concern so the top
    # entity is only instantiations + wiring).
    "power_on_reset.vhd",         # sys power-on reset counter
    "board_ctrl/frequency_measure.vhd",  # wraps colibri.frequency_counter (hides uns_array_t)
    "board_ctrl/board_ctrl_regs.vhd",  # on-board control RMM (fan PWM duty + LEDs + clk freqs, generated)
    "board_ctrl/board_ctrl.vhd",   # fan PWM + heartbeat/activity LED driver + clk freq measurement

    # Top (instantiates the blocks above)
    "mbf_serial_nco_top.vhd",
]

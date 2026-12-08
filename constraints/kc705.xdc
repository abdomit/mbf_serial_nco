# Constraints for the Xilinx KC705 demo board (XC7K325T-2FFG900C).
# mbf_serial_nco design:  a single-wire UART-frame link using two *uncorrelated*
# ~176.19 MHz clocks synthesised from the two on-board oscillators:
#   U6  SiT9102 200 MHz   -> sys_clk (UART / host domain) -> clk_tx (TX, ~176.19 MHz)
#   U45 Si570  156.25 MHz -> user_clk                     -> clk_rx (RX, ~176.19 MHz)
#
# Pin assignments based on the Xilinx / hdl-constraints KC705 board files and
# UG810.  This is the authoritative constraint file in the synthesis flow
# (syn/vivado/Manifest.py).

# ---- Clock: 200 MHz differential system clock (AD12/AD11, LVDS) -------------
# Bank 33, VCCO 1.5V (VCC1V5_FPGA).  Top level routes it through an IBUFDS +
# BUFG to the 200 MHz sys_clk, then through MMCM A to ~176.19 MHz clk_tx (TX domain).
create_clock -name sys_clk -period 5.000 -waveform {0 2.500} [get_ports clk_p];
set_property -dict { PACKAGE_PIN AD12  IOSTANDARD LVDS } [get_ports clk_p];
set_property -dict { PACKAGE_PIN AD11  IOSTANDARD LVDS } [get_ports clk_n];

# ---- Clock: 156.25 MHz USER clock (K28/K29, LVDS_25) ------------------------
# U45 Si570 default output.  Top level routes it through an IBUFDS + MMCM B to
# the ~176.19 MHz clk_rx (RX domain).  This is a *second, physically independent*
# oscillator, so clk_rx is fully asynchronous to clk_tx / sys_clk.
create_clock -name user_clk -period 6.400 [get_ports user_clk_p];
set_property -dict { PACKAGE_PIN K28  IOSTANDARD LVDS_25 } [get_ports user_clk_p];
set_property -dict { PACKAGE_PIN K29  IOSTANDARD LVDS_25 } [get_ports user_clk_n];

# ---- UART (on-board CP2103 USB-UART, Bank 15, LVCMOS25) ---------------------
# uart_rx = FPGA input  = pin M19 (CP2103 TXD -> FPGA)
# uart_tx = FPGA output = pin K24 (FPGA -> CP2103 RXD)
# The USB-UART is the bus master; the FPGA is the UART slave.  Simple 8N1, no
# hardware flow control (CP2103 RTS/CTS left unconstrained).
set_property -dict { PACKAGE_PIN M19  IOSTANDARD LVCMOS25 } [get_ports uart_rx];
set_property -dict { PACKAGE_PIN K24  IOSTANDARD LVCMOS25 } [get_ports uart_tx];
set_false_path -from [get_ports uart_rx];
set_false_path -to   [get_ports uart_tx];

# ---- User SMA GPIO (external single-wire UART-frame link) --------------------
# The single-wire UART-frame link runs over the two on-board user SMA connectors
# by default (the LOOPBACK register routes it internally instead).  Pin map from
# UG810 Table 1-27, LVCMOS25.
#   uart_gpio_p = FPGA output = USER_SMA_GPIO_P (J13, pin Y23): uart_frame_tx.tx_o
#   uart_gpio_n = FPGA input  = USER_SMA_GPIO_N (J14, pin Y24): uart_frame_rx.rx_i
# The TX serializer runs in clk_tx; the RX is an async UART front-end (clock
# recovery in clk_rx), so both are asynchronous I/O and not timed.
set_property -dict { PACKAGE_PIN Y23  IOSTANDARD LVCMOS25 } [get_ports uart_gpio_p];
set_property -dict { PACKAGE_PIN Y24  IOSTANDARD LVCMOS25 } [get_ports uart_gpio_n];
set_false_path -from [get_ports uart_gpio_n];
set_false_path -to   [get_ports uart_gpio_p];

# ---- LEDs (Bank 33, LVCMOS15) ------------------------------------------------
# led[0] = ~1 Hz heartbeat, led[1] = toggles on each received frame.
set_property -dict { PACKAGE_PIN AB8  IOSTANDARD LVCMOS15 } [get_ports led[0]];
set_property -dict { PACKAGE_PIN AA8  IOSTANDARD LVCMOS15 } [get_ports led[1]];
set_false_path -to [get_ports led[0]];
set_false_path -to [get_ports led[1]];

# ---- Cooling-fan PWM (KC705 J61 SM_FAN_PWM / U1 pin L26, Bank 15) ------------
# The on-board 12 V fan is PWM-controlled by the FPGA; the tach pin (U22) is not
# read by this design.  Bank 15 is LVCMOS25 (the UART lives there too).  It is a
# slow peripheral, so the PWM output is not a timed path.
set_property -dict { PACKAGE_PIN L26  IOSTANDARD LVCMOS25 } [get_ports fan_pwm];
set_false_path -to [get_ports fan_pwm];

# ---- AD9744 mezzanine: DAC clock + data + ADF4351 SPI (FMC1 / HPC J22) ---------
# FMC VADJ is set to 3.3 V on this card, so the single-ended user I/O is
# LVCMOS33; the REFCLK pair is a differential LVDS clock input.  Pin map confirmed
# in doc/ad9744_fmc_ebz.md (FPGA pins from UG810 Table 1-28).
#
# The DAC clock is the on-board ADF4351 REFCLK returned on FMC CLK0_M2C (H4/H5 =
# D27/C27).  PERIOD IS NOMINAL: it must match the ADF4351 output frequency the host
# programs (the value is measured back as DAC_CLK_FREQ).  This file is set for a
# 210 MHz ADF4351 (period 4.762 ns); update this period to match the PLL output.
create_clock -name dac_clk -period 4.762 [get_ports dac_clk_p];
# Bank 16 is High Range.  HR banks use LVDS_25 for differential *inputs*; plain
# LVDS is HP-only (and LVDS_33 is output-only on HR), so use LVDS_25.
set_property -dict { PACKAGE_PIN D27  IOSTANDARD LVDS_25 } [get_ports dac_clk_p];
set_property -dict { PACKAGE_PIN C27  IOSTANDARD LVDS_25 } [get_ports dac_clk_n];

# The recovered clock passes through an IDELAYE2 (host-tunable clock delay for the
# source-synchronous DB/CLK alignment).  Vivado's dedicated-clock rule
# (rule_gclkio_idelay_bufg) requires the IDELAY and the BUFG in the same half of
# the device; allow general routing instead.  Acceptable here because the IDELAY
# is the intended delay and dac_clk is already its own asynchronous clock group.
set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets dac_clk_delayed];

# DAC data bus DB13..DB00 (single-ended LVCMOS33, DB13 = MSB).
set_property -dict { PACKAGE_PIN H26 IOSTANDARD LVCMOS33 } [get_ports {dac_data[13]}];
set_property -dict { PACKAGE_PIN H27 IOSTANDARD LVCMOS33 } [get_ports {dac_data[12]}];
set_property -dict { PACKAGE_PIN G28 IOSTANDARD LVCMOS33 } [get_ports {dac_data[11]}];
set_property -dict { PACKAGE_PIN H30 IOSTANDARD LVCMOS33 } [get_ports {dac_data[10]}];
set_property -dict { PACKAGE_PIN F28 IOSTANDARD LVCMOS33 } [get_ports {dac_data[9]}];
set_property -dict { PACKAGE_PIN G29 IOSTANDARD LVCMOS33 } [get_ports {dac_data[8]}];
set_property -dict { PACKAGE_PIN E29 IOSTANDARD LVCMOS33 } [get_ports {dac_data[7]}];
set_property -dict { PACKAGE_PIN E28 IOSTANDARD LVCMOS33 } [get_ports {dac_data[6]}];
set_property -dict { PACKAGE_PIN E30 IOSTANDARD LVCMOS33 } [get_ports {dac_data[5]}];
set_property -dict { PACKAGE_PIN D28 IOSTANDARD LVCMOS33 } [get_ports {dac_data[4]}];
set_property -dict { PACKAGE_PIN G30 IOSTANDARD LVCMOS33 } [get_ports {dac_data[3]}];
set_property -dict { PACKAGE_PIN F30 IOSTANDARD LVCMOS33 } [get_ports {dac_data[2]}];
set_property -dict { PACKAGE_PIN B30 IOSTANDARD LVCMOS33 } [get_ports {dac_data[1]}];
set_property -dict { PACKAGE_PIN A30 IOSTANDARD LVCMOS33 } [get_ports {dac_data[0]}];

# ADF4351 programming SPI (single-ended LVCMOS33).  adf_ce = ADF4351_CS (held high),
# adf_le = ADF4351_LE (latch-enable stroke), adf_data = ADF4351_D, adf_sclk = ADF4351_CLK.
set_property -dict { PACKAGE_PIN H24 IOSTANDARD LVCMOS33 } [get_ports adf_sclk];
set_property -dict { PACKAGE_PIN G27 IOSTANDARD LVCMOS33 } [get_ports adf_data];
set_property -dict { PACKAGE_PIN B29 IOSTANDARD LVCMOS33 } [get_ports adf_le];
set_property -dict { PACKAGE_PIN H25 IOSTANDARD LVCMOS33 } [get_ports adf_ce];

# ---- Clock-domain crossing ----------------------------------------------------
# The two ~176.19 MHz clock domains are generated from two physically separate
# oscillators, so they are truly asynchronous.  Even sys_clk <-> clk_tx (both U6
# derived) meet only through the gray-code CDC primitives, whose synchronizer
# registers are intentionally metastable-tolerant and must not be timing-closed.
# Every crossing is handled structurally by the generic CDC primitives and must
# NOT be timed across the boundary.
set_clock_groups -asynchronous \
    -group [get_clocks sys_clk] \
    -group [get_clocks clk_i_tx] \
    -group [get_clocks -include_generated_clocks user_clk] \
    -group [get_clocks dac_clk];

# uart — UART ↔ Wishbone front-end

The UART front-end of the mbf_serial_nco design: a 115200 8N1 serial link (on the
on-board CP2103 USB-UART) that is always in **register/command mode** (there is no
raw loopback). It exposes `rx_valid`/`tx_busy` and drives a Wishbone master into a
**`xwb_crossbar`** that routes to the Cheby-generated register slaves
(`mbf_serial_nco_sys_regs`, `link_tx_regs`, `link_rx_regs`, `link_stats_regs`,
`link_gen_regs`, `ad9744_ctrl_regs`, `ad9744_stream_gen_regs`, `board_ctrl_regs`).

The raw transceivers come from **general-cores** (`ip-cores/general-cores`,
module `modules/wishbone/wb_uart/`).

## Files

- `uart_reg_bridge.vhd` — UART command parser / **Wishbone master** (binary protocol).
- `uart_bridge.vhd` — `uart_bridge` wrapper instantiating the general-cores
  transceivers + `uart_reg_bridge`.
- general-cores transceivers (from `ip-cores/general-cores/…/wb_uart/`):
  - `uart_async_rx.vhd` — receiver (start-bit detect, 8× oversampling, `rx_error_o`).
  - `uart_async_tx.vhd` — transmitter (8 data / no parity / 1 stop, LSB first).
  - `uart_baud_gen.vhd` — baud tick generator (1× and 8× ticks).

## Clocking

Default baud rate is **115200**. `uart_baud_gen` is a fractional accumulator that
produces a `baud_tick` (1× baud, used by the transmitter) and a `baud8_tick`
(8× baud, used by the receiver). With a 200 MHz clock the accumulator increment is
`(BAUD_RATE*4096 + (CLK_FREQ/256)) / (CLK_FREQ/128)` = **302**, which gives a
bit-rate error well within UART tolerance. Clock frequency and baud rate stay
generics in `mbf_serial_nco_top.vhd` (`CLK_FREQ`, `BAUD_RATE`) and are passed into
`uart_bridge`.

The general-cores transceivers and baud generator **require a reset**
(`rst_n_i`, active low) — the internal power-on reset in `mbf_serial_nco_top`
supplies it.

## TX handshake

The general-cores transmitter exposes only `tx_busy_o` (high while a byte is on
the wire) — there is **no** explicit "byte complete" pulse. `uart_bridge`
derives one from the **falling edge** of `tx_busy` and feeds it to
`uart_reg_bridge` as `tx_done_i`, so the bridge can pace multi-byte responses
without overlapping bytes.

## UART protocol (binary, big-endian data)

- **Read** — send `[0x5A][0x02][ADDR_H][ADDR_L]`; reply `[0x5A][0x02][ADDR_H][ADDR_L][STATUS][D31..D0]` (9 bytes).
- **Write** — send `[0x5A][0x01][ADDR_H][ADDR_L][D31..D0]`; reply `[0x5A][0x01][ADDR_H][ADDR_L][STATUS]` (5 bytes).
- `ADDR_H`/`ADDR_L` together form the **16-bit** byte address (msb-first). The
  UART bridge is the crossbar's single master; the crossbar routes each window to
  one of the Cheby register slaves (`mbf_serial_nco_sys_regs` 0x00,
  `link_tx_regs` 0x80, `link_rx_regs` 0x100, `link_stats_regs` 0x180,
  `link_gen_regs` 0x200, `ad9744_ctrl_regs` 0x240,
  `ad9744_stream_gen_regs` 0x280, `board_ctrl_regs` 0x300).
- `STATUS` = `0x00` OK, `0x01` bus error (a whistle for an address outside any map
  window, or a word offset within a map that has no register).

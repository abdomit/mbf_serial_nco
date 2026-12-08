# mbf_serial_nco — register map

This is the complete UART register-map reference for `mbf_serial_nco`. The on-board CP2103
USB-UART bridges a single Wishbone master into a **`xwb_crossbar`** with **eight
Cheby-generated register slaves**, each on a clean window; the counter/status logic lives in
the enclosing module.

The host tools derive their register names and offsets automatically from the generated
constants in `software/generated/<name>.py` (this file is the authoritative human-readable
reference). Access the registers with `mbf_serial_nco_client.py` `read`/`write` (by name or
byte address), or with the raw-address `regio_client.py`.

> An address outside a window is a crossbar bus error; an unmapped word inside a map is a
> Cheby `bus-error`; both report as `STATUS` 0x01.

## Address map

| slave | base | window | map |
|---|---|---|---|
| 0 | 0x00 | 0x40 | `mbf_serial_nco_sys_regs` — IDENT / VERSION / LOOPBACK / GIT_REV / GIT_DIRTY |
| 1 | 0x80 | 0x40 | `link_tx_regs` — TX status (streaming), err-inject control/rate/status |
| 2 | 0x100 | 0x40 | `link_rx_regs` — RX status/stats, RX baud, seq/lost count |
| 3 | 0x180 | 0x80 | `link_stats_regs` — received-data statistics (data rate, avg/min/max/std, per-second + cumulative) |
| 4 | 0x200 | 0x40 | `link_gen_regs` — signal generator (mode, sine freq/amplitude, DC level, manual value/trigger) |
| 5 | 0x240 | 0x40 | `ad9744_ctrl_regs` — DAC data-rate / mean / min/max, ADF4351 SPI, DAC-clock frequency |
| 6 | 0x280 | 0x80 | `ad9744_stream_gen_regs` — DAC stream generator (free-running sine: freq, amp, DC offset) + phase-increment statistics |
| 7 | 0x300 | 0x40 | `board_ctrl_regs` — on-board control (fan PWM duty, user LEDs, measured `clk_tx`/`clk_rx` frequency) |

## Registers by absolute byte address

(absolute byte address = base + relative offset)

| addr | name | map | access | notes |
|---|---|---|---|---|
| 0x00 | IDENT | sys | ro | `0x00545831` ("TX1") |
| 0x04 | VERSION | sys | ro | `0x00010000` (1.0.0) |
| 0x08 | LOOPBACK | sys | rw | bit0 `loopback` (reset 0). 0 = external single-wire link on the USER SMA GPIO connectors (`uart_gpio_p`/`uart_gpio_n`); 1 = internal loopback (`uart_frame_tx.tx_o` -> `uart_frame_rx.rx_i`). Change while the link is idle |
| 0x0C | GIT_REV | sys | ro | short source commit SHA (`git rev-parse --short HEAD`) as an unsigned 32-bit integer, from the generated `build_info_pkg` |
| 0x10 | GIT_DIRTY | sys | ro | bit0 `dirty` — 1 if the worktree had uncommitted changes when the bitstream was built |
| 0x80 | STATUS | tx | ro | bit0 `tx_busy` (streaming-started latch) |
| 0x84 | ERR_CTRL | tx | rw | bit0 `en`, bit1 `class` (0=bit-flip, 1=framing), bit2 `style` (0=single-shot, 1=continuous), bit3 `trigger` (write-1 pulse, arms a single-shot) |
| 0x88 | ERR_RATE | tx | rw | continuous-mode corruption probability `p/2^32` in bits[31:0] |
| 0x8C | ERR_STAT | tx | ro | bit31 `inj_done` (sticky), bits[23:0] injections performed |
| 0x100 | STATUS | rx | ro | bit0 `rx_lock`, bit1 `frame_ok`, bit2 `crc_err`, bit3 `frame_err` |
| 0x104 | BAUD | rx | rw | RX UART baud-rate divider; default `0x10000` (max) |
| 0x108 | FRAME_RX_CNT | rx | ro | frames received |
| 0x10C | CRC_ERR_CNT | rx | ro | frames with bad CRC |
| 0x110 | FRAME_ERR_CNT | rx | ro | frames with a UART framing error |
| 0x114 | RX_SEQ | rx | ro | sequence number of the last CRC-valid frame (bits[15:0]) |
| 0x118 | LOST_CNT | rx | ro | cumulative frames lost, detected as a forward sequence gap between consecutive CRC-valid frames |
| 0x11C | STAT_RST | rx | rw | bit0 `rst` (write 1 → clear the RX statistics; autoclear pulse) |
| 0x180 | RST | stats | rw | bit0 `rst` (write 1 → reset the **cumulative** data statistics; autoclear pulse) |
| 0x184 | CNT_1S | stats | ro | frames in the last completed 1-s window = measured **data rate** (frames/s) |
| 0x188 | MIN_1S_LO/HI | stats | ro | last-second `min` (48-bit signed value sign-extended to 64 bits) |
| 0x190 | MAX_1S_LO/HI | stats | ro | last-second `max` (48-bit signed value sign-extended to 64 bits) |
| 0x198 | SUM_1S_LO/MID/HI | stats | ro | last-second `sum` (signed 96-bit accumulator) |
| 0x1A4 | SUMSQ_1S_LO/MID/HI/VHI | stats | ro | last-second sum-of-squares (unsigned 128-bit accumulator) |
| 0x1B4 | CNT_CUM | stats | ro | cumulative samples since reset |
| 0x1B8 | MIN_CUM_LO/HI | stats | ro | cumulative `min` (sign-extended 48-bit signed) |
| 0x1C0 | MAX_CUM_LO/HI | stats | ro | cumulative `max` (sign-extended 48-bit signed) |
| 0x1C8 | SUM_CUM_LO/MID/HI | stats | ro | cumulative `sum` (signed 96-bit accumulator) |
| 0x1D4 | SUMSQ_CUM_LO/MID/HI/VHI | stats | ro | cumulative sum-of-squares (unsigned 128-bit accumulator) |
| 0x1E4 | SNAP | stats | rw | bit0 `snap` (write 1 → latch an atomic snapshot of the cumulative statistics; autoclear pulse) |
| 0x200 | CTRL | gen | rw | bit2 `en` (stream on/off), bits[1:0] `mode` (0=manual, 1=DC, 2=sine) |
| 0x204 | FREQ | gen | rw | sine **phase increment** (2^32 = one cycle); host-computed from Hz + frame rate |
| 0x208 | AMPL_LO | gen | rw | sine `x0` seed[31:0] (= amplitude / CORDIC gain, host-computed; 48-bit signed, bit47=sign) |
| 0x20C | AMPL_HI | gen | rw | sine `x0` seed[47:32] |
| 0x210 | DC_LO | gen | rw | DC bias[31:0] (48-bit signed, bit47=sign): the level in DC mode, the sine offset in sine mode |
| 0x214 | DC_HI | gen | rw | DC bias[47:32] |
| 0x218 | DATA_LO | gen | rw | manual value[31:0] (48-bit signed, bit47=sign) |
| 0x21C | DATA_HI | gen | rw | manual value[47:32] |
| 0x220 | TRIG | gen | rw | bit0 `trig` (write 1 → send the manual value once; autoclear pulse) |
| 0x224 | STATUS | gen | ro | bit0 `streaming` (DC/sine stream enabled) |
| 0x240 | RATE | ctrl | ro | stream samples in the last 1-s window = data rate (samples/s) |
| 0x244 | CNT | ctrl | ro | samples in the last completed ~10 Hz window (100 ms); the count never wraps |
| 0x248 | SUM_LO | ctrl | ro | sum[31:0] of the 14-bit DAC word over the last ~10 Hz window (96-bit signed) |
| 0x24C | SUM_MID | ctrl | ro | sum[63:32] over the last ~10 Hz window |
| 0x250 | SUM_HI | ctrl | ro | sum[95:64] over the last ~10 Hz window |
| 0x254 | RST | ctrl | rw | bit0 `rst` — clear the CNT/SUM window (autoclear pulse) |
| 0x258 | SPI_DATA | ctrl | rw | ADF4351 32-bit register word (register address in the low bits) |
| 0x25C | SPI_GO | ctrl | rw | bit0 `go` — shift SPI_DATA out MSB-first over the SPI (autoclear pulse) |
| 0x260 | DAC_CLK_FREQ | ctrl | ro | measured `dac_clk` (ADF4351 REFCLK) frequency in Hz |
| 0x264 | STATUS | ctrl | ro | bit0 `stream_active` (a sample was recently produced), bit1 `spi_busy` |
| 0x268 | DAC_CLK_DELAY | ctrl | rw | IDELAY tap count (0..31, ~78 ps/tap) for the recovered `dac_clk` clock input (source-synchronous alignment) |
| 0x26C | DAC_CLK_DELAY_LD | ctrl | rw | bit0 `ld` — load DAC_CLK_DELAY into the `dac_clk` IDELAYE2 (autoclear pulse) |
| 0x270 | DAC_DATA_EDGE | ctrl | rw | bit0 `sel` — 0 = launch DB on rising `dac_clk` edge, 1 = falling (half-period shift) |
| 0x274 | MIN | ctrl | ro | min 14-bit DAC word over the last ~10 Hz window (signed, sign-extended) |
| 0x278 | MAX | ctrl | ro | max 14-bit DAC word over the last ~10 Hz window (signed, sign-extended) |
| 0x280 | FREQ | stream | rw | sine phase increment (2^32 = one cycle) |
| 0x284 | AMPL_LO | stream | rw | sine CORDIC `x0` seed[31:0] (= amplitude / K) |
| 0x288 | AMPL_HI | stream | rw | sine seed[47:32] |
| 0x28C | DC_LO | stream | rw | sine DC offset[31:0] (48-bit signed) |
| 0x290 | DC_HI | stream | rw | sine DC offset[47:32] |
| 0x294 | RST | stream | rw | bit0 `rst` — reset the dac_clk-domain datapath (autoclear pulse; useful after reconfiguring the ADF4351) |
| 0x298 | FREQ_SEL | stream | rw | bit0 `sel` — 0 = legacy `FREQ` phase increment, 1 = external 48-bit `freq_ext_i` (**reset default 1**; linear `0..0xFFFFFFFFFFFF → 0..FREQ_RF` Hz) |
| 0x29C | OFFSET_LO | stream | rw | frequency offset[31:0] — added to `freq_ext_i` (48-bit unsigned, combined with OFFSET_HI); only effective when `FREQ_SEL.sel=1` |
| 0x2A0 | OFFSET_HI | stream | rw | frequency offset[47:32] — only the low 16 bits are used |
| 0x2A4 | PHASE_RST | stream | rw | bit0 `rst` — clear the phase-increment statistics window (autoclear pulse) |
| 0x2A8 | PHASE_CNT | stream | ro | dac_clk cycles in the last completed ~10 Hz statistics window (= sample count) |
| 0x2AC | PHASE_MIN_LO | stream | ro | last-window min phase increment[31:0] (unsigned 48-bit) |
| 0x2B0 | PHASE_MIN_HI | stream | ro | last-window min phase increment[47:32] |
| 0x2B4 | PHASE_MAX_LO | stream | ro | last-window max phase increment[31:0] (unsigned 48-bit) |
| 0x2B8 | PHASE_MAX_HI | stream | ro | last-window max phase increment[47:32] |
| 0x2BC | PHASE_SUM_LO | stream | ro | last-window sum[31:0] (unsigned 96-bit) |
| 0x2C0 | PHASE_SUM_MID | stream | ro | last-window sum[63:32] (unsigned 96-bit) |
| 0x2C4 | PHASE_SUM_HI | stream | ro | last-window sum[95:64] (unsigned 96-bit) |
| 0x2C8 | PHASE_SUMSQ_LO | stream | ro | last-window sum of squares[31:0] (unsigned 128-bit) |
| 0x2CC | PHASE_SUMSQ_MID | stream | ro | last-window sum of squares[63:32] |
| 0x2D0 | PHASE_SUMSQ_HI | stream | ro | last-window sum of squares[95:64] |
| 0x2D4 | PHASE_SUMSQ_VHI | stream | ro | last-window sum of squares[127:96] |
| 0x300 | FAN_PWM | board | rw | bits[7:0] `duty` — cooling-fan PWM duty cycle 0..255, **default 0x80 = 50%** |
| 0x304 | CLK_TX_FREQ | board | ro | measured `clk_tx` frequency vs `sys_clk`, in Hz |
| 0x308 | CLK_RX_FREQ | board | ro | measured `clk_rx` frequency vs `sys_clk`, in Hz |

## Notes

### STATUS is split by owner

The TX map reports `tx_busy` (a streaming-started latch, since the always-on transmitter
never stops), the RX map reports `rx_lock`/`frame_ok`/`crc_err`/`frame_err`, the generator
reports `streaming`. The TX baud is **fixed** by the always-on transmitter (divider
`0x10000`); the RX map still owns its BAUD divider, which `loop`/`gen` set to `0x10000` to
match (the loopback needs equal rates on the single wire).

### `RX_SEQ` / `LOST_CNT`

These give a receiver-side, per-frame account of loss that does not race the slow UART
counter reads (unlike a host-side `TX − RX`). Only CRC-valid frames advance `RX_SEQ`, so a
forward gap between two consecutive good frames equals the frames lost. `LOST_CNT` is best
at low/moderate drop — under heavy corruption, where few frames arrive intact, it
under-counts by design.

### Statistics reset

`write STAT_RST 1` (`0x11C`, `link_rx_regs`) clears `FRAME_RX_CNT`, `CRC_ERR_CNT`,
`FRAME_ERR_CNT`, `RX_SEQ` and `LOST_CNT` in one step; it does not stop the transmitter.
`write RST 1` (`0x180`, `link_stats_regs`) resets only the **cumulative** data statistics.

### Atomic cumulative read (`SNAP`)

Because the cumulative counters are live, reading them over the slow UART at different
instants would race (`avg` inflated). A write to `SNAP` (`0x1E4`) latches the whole
cumulative window into a shadow atomically, and the exposed `CNT_CUM`/`MIN_CUM`/`SUM_CUM`/
`SUMSQ_CUM` registers return that frozen snapshot. The host tools (`stats`, `link_monitor`)
write `SNAP=1` before reading, so their cumulative `avg`/`std` are exact; a bare read
returns the last snapshot.

### `FREQ`/`DC` semantics (`link_gen_regs`)

`FREQ` holds the **phase increment**, not Hz: the host derives it from the wanted frequency
and the UART frame rate. In sine mode `DC` adds a signed 48-bit offset
(`sample = AMPL·sin(phase)+DC`); in DC mode `DC` is the constant level. **Gotcha:** `sine 0`
(frozen phase) is **not** the same as "send 0" — use `dc 0` for a literal zero; `sine 0`
keeps oscillating at `AMPL·sin(θ₀)`.

### `ad9744_stream_gen` frequency source

The generator is a **free-running sine** (`AMPL·sin(phase) + DC`, one sample per dac_clk
cycle); there is no enable/mode control, so the stream is always on. `DC` is the sine's DC
offset (a constant level is `sine 0 --offset ...`). The frequency comes from the external
48-bit `freq_ext_i` code by default (`FREQ_SEL.sel` resets to 1), or — with `FREQ_SEL.sel =
0` — from the legacy `FREQ` phase increment. The `freq_ext_i` code is linear
(`0 → 0 Hz`, `0xFFFFFFFFFFFF → FREQ_RF` Hz) and is converted to a phase increment in
`sys_clk`; at the top level it is driven by the received RX payload (`freq_ext_rx`).
`OFFSET_LO`/`OFFSET_HI` (48-bit unsigned) are **added to the `freq_ext_i` code** before this
conversion (wrapping mod 2^48), so the host can bias the link-follow frequency setpoint;
they only apply when `FREQ_SEL.sel = 1`.

### `PHASE_*` statistics

These report the **phase increment actually fed to the accumulator** (`phase_inc`, 48-bit
unsigned) — the "real frequency generated": with `FREQ_SEL.sel=1` this is the external
`freq_ext_i` code after `OFFSET` addition and scaling; with `FREQ_SEL.sel=0` it is the legacy
`FREQ` value (shifted up into the 48-bit window). It is sampled every dac_clk cycle
(time-weighted) over a fixed ~10 Hz window and published at each boundary (`PHASE_CNT`
= dac_clk cycles, so the host derives `avg = sum/count`,
`std = sqrt(count·sumsq − sum²)/count`, and converts to Hz via `f = phase_inc·dac_clk/2⁴⁸`).
All values are **unsigned** (`0..0xFFFF_FFFF_FFFF`).

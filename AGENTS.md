# mbf_serial_nco — single-wire UART-frame link

VHDL for the **KC705** (`XC7K325T-2FFG900C`): a single-wire UART-frame link between two
**~176.19 MHz** clock domains, built headlessly with `hdlmake` + Vivado batch. `README.md`
is the user-facing guide; the register table is in `doc/register-map.md`; `doc/` the
hardware reference. The KC705's FMC
`VADJ` is set to **3.3 V**, so FMC user I/O is **`LVCMOS33`** (single-ended DAC data) /
**`LVDS`** (differential). The AD9744 FMC pin map (data `DB13..DB00`, `REFCLK` `CLK0_M2C`,
ADF4351 SPI) is confirmed in `doc/ad9744_fmc_ebz.md` and already in
`constraints/kc705.xdc`. The DIO5's unofficial pin map must still be confirmed against its
schematic before it is constrained.

## Agent workflow — managed background tasks

**Never** run a long command (build / `bitstream` / `program` / FPGA tests)
in the foreground shell (it is killed at ~120 s), and **never** use a raw `nohup ... &` +
log redirect (it is orphaned, invisible, and gives no completion notification). Run them
through the harness's **managed background-task** mechanism (shell tool with
`background: true`), with the full env (incl. the license vars), and **do not poll** — end
your turn and continue when the completion notification arrives.

## Hardware

The FPGA sits on a **Raspberry Pi** (host in `config.yml` → `rpi_host`, the single
project configuration file at the repo root) over micro-USB (on-board
FT2232H JTAG + CP2103 UART), reached from the build host over **TCP** (no `ssh`/serial
device on the host). Both Pi servers are **systemd-managed** with **udev-pinned** nodes:
`software/target/udev/99-mbf_serial_nco.rules` maps the CP2103 (`10c4:ea60`) and FT2232H
(`0403:6010`); systemd (`software/target/systemd/`) starts `regio_server` (TCP 4000) and
`fpga_prog_server` (TCP 4001). Install with `sudo scripts/install_pi_services.sh` (glue
only — the app is a git checkout in `/home/pi/mbf_serial_nco`). The register service opens the
stable symlink `/dev/mbf_serial_nco_uart`.

- **Program** (SRAM): `software/host/tools/program_fpga.sh` (TCP 4001 → `fpga_prog_server.sh` →
  `openFPGALoader`, `CABLE=digilent`, `PART=xc7k325tffg900`), bitstream
  `syn/vivado/mbf_serial_nco.runs/impl_1/mbf_serial_nco_top.bit`; waits the mandatory **20 s** after
  programming.
- **Registers**: `regio_server.py` on the Pi (TCP 4000) wraps the UART; use
  `software/host/lib/regio_client.py` (raw address) or `mbf_serial_nco_client.py` (named regs).

## Build

Use `./scripts/run.sh <target>` (bootstraps a project-local make — there is **no system
`make`**). Gotchas:
- `setup_env.sh` installs `hdlmake` + `cheby` (from GitHub, not PyPI); `setup_make.sh` GNU
  make; `setup_vivado_deps.sh` Vivado's X11 libs into `.vivado-deps/`. All gitignored, no
  sudo.
- `ip-cores/general-cores` (pinned) provides the UART transceivers + `wishbone_pkg` incl.
  `xwb_crossbar`; `ip-cores/colibri` (pinned, unmodified) provides `cc_fifo`/`synchro_pulse`/
  …, compiled by the project-side `rtl/colibri/Manifest.py` into a `colibri` library.
  `make hdlmake` pulls both via `make submodules`.
- Registers are **Cheby-generated**: the source of truth is each `rtl/*/*.cheby`;
  `scripts/gen_regmap.sh` (also `make gen-regmap`) produces the slave `.vhd` +
  `software/generated/<name>.py`, both **gitignored**. Commit the `.cheby` and re-run
  gen-regmap.
- **After changing any `Manifest.py` or a `.cheby`, run `make clean` before `hdlmake`** so
  `files.tcl` regenerates.
- Vivado is **2024.2** and not on `PATH` (`VIVADO_BIN`); export the license env vars before
  `make bitstream`; if it fails to launch see the `vivado` skill. If the hierarchy won't
  parse, use `hdlmake -a makefile`.

## Frame format

`uart_frame_tx` (clk_tx) emits `[SFD 0x7E][payload 6 B, MSB first][SEQ 2 B, MSB first]
[CRC-16/CCITT 2 B, MSB first]`, each byte UART-framed (LSB-first on the wire) via the
general-cores `uart_async_tx`. The **SEQ** is a per-frame auto-incrementing 16-bit
sequence, CRC-protected (the CRC covers `{payload, seq}`), so the receiver detects
**lost frames** by a sequence gap. The bit rate is fixed by the always-on transmitter
(divider `0x10000`). `uart_frame_rx` (clk_rx) recovers the bytes (8× oversampling),
reassembles the frame and checks the CRC (`frame_ok`/`crc_err`); `rx_lock` asserts once
an SFD has been seen (link active).

## Architecture / CDC

The two ~176.19 MHz domains are truly asynchronous (U6 → MMCM A, U45 → MMCM B). Each crossing is
inside a self-contained register module (`uart_frame_tx`: sys↔clk_tx; `uart_frame_rx`:
sys↔clk_rx), so the top just wires them. The SDC cuts all clock-tree timing with
`set_clock_groups -asynchronous` (groups `sys_clk`, `clk_i_tx`, `user_clk` incl. generated,
`dac_clk`) because every crossing uses CDC primitives that must not be timing-closed.
Crossings:

- Generator config `sys_clk → clk_tx` (CTRL/FREQ/AMPL/DC/DATA level, TRIG pulse): `signal_gen`
  via `colibri.synchro`/`synchro_pulse`. The TX **data plane doesn't cross clocks**:
  `signal_gen` (clk_tx) drives the TX wrapper directly; the always-on wrapper reports ready
  (`tx_ready_o` = 1), so the source is never back-pressured.
- RX baud divider (sys→clk_rx): `colibri.synchro` (2-stage level).  The TX datapath baud
  is **fixed** by the always-on child (0x10000), so the TX map no longer owns a BAUD reg
  (the error injector's baud counter is fed the same constant in the wrapper).
- RX data `clk_rx → sys_clk`: `colibri.cc_fifo` (51-bit `{data[47:0],frame_ok,crc_err,
  frame_err}`); `RX_SEQ`/`LOST_CNT` crossed separately with 2-stage level synchros.
- `tx_done`/`err_done` `clk_tx → sys_clk`: `colibri.synchro_pulse`. `tx_busy`/`rx_lock`/
  `streaming` → `sys_clk`: 2-FF level synchros.

The RX `cc_fifo` is **non-FWFT** (`g_ENABLE_FWFT=false`), equal widths, `g_NUM_WORDS=64`
(→ block RAM), so `q_o` is a registered read (valid one cycle after `rdreq`); `uart_frame_rx`
accounts for it with `rx_rden_d`. `reset_i` is the OR of the two domain resets.

## `frame_err`

Asserts when `uart_async_rx` reports a byte error while a frame is being collected, but does
**not** corrupt data — the CRC still validates the frame. Since `rx_ready_o`/`rx_error_o` are
mutually exclusive, `uart_frame_rx` latches `frame_err` on `uart_err` **outside** the
`uart_ready` guard, keeps the recovered bytes, and the frame still completes. It's a
per-frame sticky tag.

## Constraints

`constraints/kc705.xdc`: 200 MHz diff (AD12/AD11), 156.25 MHz user (K28/K29), UART M19/K24,
LEDs AB8/AA8, fan PWM (`SM_FAN_PWM` U1 `L26`, Bank 15, `LVCMOS25`), AD9744 DAC
clock/data/ADF4351 SPI, async `clock_groups`. No XADC/SRAM; the fan tach (`U22`) isn't read.
On-board UART (Bank 15) + LEDs (Bank 33) are on non-`VADJ` rails → `LVCMOS25`/`LVCMOS15`.
FMC I/O is on 3.3 V `VADJ`, so AD9744 data + ADF4351 SPI = `LVCMOS33`; `REFCLK` (`CLK0_M2C`
H4/H5 = D27/C27) = `LVDS_25` (Bank 16 is High Range).

## AD9744 DAC output

`ad9744_stream_gen` + `ad9744_ctrl` are self-contained; the top only wires them, their
crossbar slaves (5/6) and the stream.

- `ad9744_stream_gen` **datapath is in `dac_clk`**, emitting one sample every `dac_clk`
  cycle (full ~210 MSPS, not capped by 200 MHz `sys_clk`). It's a **free-running sine**
  `AMPL·sin(phase)+DC` (no enable/mode — always streams; `DC` is the offset, a constant level
  = freq 0 with the value in `DC`). Its map is in `sys_clk`; config (freq/amplitude/DC)
  crosses via `colibri.synchro`, `RST` via `synchro_pulse`. The frequency source is
  `FREQ_SEL.sel` (**reset 1**): `0` = the legacy `FREQ` phase increment, `1` = the external
  48-bit `freq_ext_i` code (linear `0 → 0 Hz`, `0xFFFF… → FREQ_RF` Hz, the value of
  `config.yml` `freq_rf` — the generated `board_config_pkg` constant `C_FREQ_RF`,
  currently 352.374 MHz), converted to a phase increment in `sys_clk`. `freq_ext_i` = the received
  payload `freq_ext_rx`, so the DAC follows the link by default. The **phase accumulator is
  48-bit** (`PHASE_WIDTH`), wider than the 32-bit CORDIC `z` word (fed the top 32 bits,
  phase-truncation), so a small `freq_ext_i` still advances the low fractional bits and
  produces a genuinely low output frequency (down to `dac_clk/2^48`) instead of being
  truncated to 0 — a code of 1 is a non-zero (sub-µHz) tone, not DC. A code pushing
  `f ≥ dac_clk/2` (105 MHz) aliases to `dac_clk − f`; `f ≥ dac_clk` wraps the 48-bit
  increment. It drives `ad9744_ctrl` (valid-only, no back-pressure).
- `ad9744_ctrl` consumes the **dac_clk** 14-bit stream (the top slices `[31:18]` of the
  48-bit sample) and writes the bus 1:1, holding the last value when the stream stops.
  Same-domain so **no CDC FIFO**; valid-only. Its map (`ad9744_ctrl_regs`, sys_clk) reports
  `RATE` (samples/s), `CNT`/`SUM` over the 14-bit DAC **word** in a fixed ~10 Hz window
  (mean = sum/count, host-derived; `RST` clears it), the ADF4351 SPI
  (`SPI_DATA`/`SPI_GO`) and `DAC_CLK_FREQ` (a `colibri.frequency_counter`). Stats live in
  `dac_clk` and cross back. `dac_clk` is a **4th async clock group**, so these are the only
  CDC — no new XDC entry. The window is `DAC_CLK_FREQ_HZ` dac_clk cycles (generic, default
  210 MHz; it must match the ADF4351 or reported samples/s is off — the FPGA measures the
  real value as `DAC_CLK_FREQ`).

### Boot-time initialisation (`sys_init`)

On power-up the DAC clock and the clock/data alignment are **configured automatically** by a
generic one-shot Wishbone master, `sys_init` (`rtl/sys_init/`), instantiated in the top and
muxed onto the single crossbar master only during boot (the UART host owns the bus as soon as
it is done). It walks a table of register writes (`G_WRITES`, a generic `t_wb_write_array`,
so any number of init writes can be added) with two configurable delays — `G_START_DELAY`
(cycles before the first write) and `G_WRITE_GAP` (cycles between writes) — and drives them
over the bus exactly like a host access, so `ad9744_ctrl` is *not* modified. The default
sequence:

1. Programs the on-board **ADF4351** over SPI (R5 → R0) to the nominal **210 MHz** DAC
   clock — the same six words as `software/host/tools/adf4351.yml`
   (`R4 = 0x00CC816C`, aux RF output enabled via DB8 = 1, so the FPGA sees `dac_clk` on FMC
   `CLK0_M2C`).
2. Applies the **KC705 clock/data alignment**: `DAC_DATA_EDGE = 0` (rising),
   `DAC_CLK_DELAY = 31` (tap 31/31), `DAC_CLK_DELAY_LD = 1` (load the IDELAY tap).

The gap/settling is safe for the 32-bit ADF4351 SPI shift (~65 sys_clk cycles) and the
`IDELAYCTRL` lock, so no explicit polling is needed. The result is that `DAC_CLK_FREQ` reads
~210 MHz and the DB data is already aligned at boot; the `software/host/tools/` host tools
(`adf4351_prog.py`, `sweep_delay.py`) remain available to re-program or re-align to a
different clock/phase.

## Full signal path: host command → DAC output

The link is a **single wire** that by default runs over the two on-board **USER SMA GPIO**
connectors (`uart_frame_tx.tx_o` → `USER_SMA_GPIO_P`, `USER_SMA_GPIO_N` →
`uart_frame_rx.rx_i`); the `LOOPBACK` register (`mbf_serial_nco_sys_regs`, offset `0x08`,
reset 0) selects an **internal loopback** (`uart_frame_tx.tx_o` → `uart_frame_rx.rx_i`,
via `uart_serial_tx`/`uart_serial_rx`) instead. The on-board `uart_rx`/`uart_tx` are a
separate host interface. A host
action reaches the DAC across four clock domains — `sys_clk` → `clk_tx`(TX `signal_gen`) →
`clk_rx`(RX `uart_frame_rx`) → `dac_clk` — each crossing on the Colibri primitives above:

- **TX**: `signal_gen` (clk_tx) streams a 48-bit sample per frame (sine / DC / `DATA`+`TRIG`
  one-shot) into the TX wrapper; the always-on wrapper reports ready (`tx_ready_o` = 1), so the
  source is never back-pressured.
- **RX**: `uart_frame_rx` (clk_rx) recomposes each CRC-valid frame as `data_lo_o`/`data_hi_o`
  (sys_clk) with `rx_valid_o`; `mbf_serial_nco_top` reassembles `freq_ext_rx` and fans it out to
  exactly two consumers (same signal, two interpretations): `link_stats.data_i` (**signed**,
  bit 47 = sign) and `ad9744_stream_gen.freq_ext_i` (**unsigned** frequency code). The output
  frequency is the *magnitude* of that code; the waveform is the DAC's own sine.

**Gotcha — `sine 0` is not "send 0"; use `dc 0`.** To put a literal zero (or any constant)
on the DAC, drive the payload:
- `tx_gen.py dc 0` → DC mode, 48-bit level 0 → every frame carries 0 → `freq_ext_rx=0` →
  code 0 → 0 Hz → **constant** output (verified: RX payload min=max=avg=0; `ad9744_ctrl`
  MIN=MAX=7, mean 7.0, RATE 210 M).
- `tx_gen.py sine 0` → freezes the link generator's phase (FREQ increment 0), so it transmits
  `AMPL·sin(θ₀)` (default full-scale AMPL) — a large non-zero code → the DAC **keeps
  oscillating** (verified MIN −4097, MAX 4096). Use `dc <level>` for a literal level, or
  `sine <hz> --offset <level>` to bias a tone.

`data_lo_o`/`data_hi_o` is wired only to `link_stats` and `freq_ext_i` (not a system
register), so observe the payload via `read_rx_stats`/`tx_gen.py watch`.

## Register map — implementation notes

(Full table in `doc/register-map.md`.) The UART bridge is one Wishbone master into a `xwb_crossbar`
(`g_num_masters=1`, `g_num_slaves=8`, `g_registered=false`); bases/masks are the constants in
`rtl/mbf_serial_nco_top.vhd`:
- slave 0 `mbf_serial_nco_sys_regs` 0x00, 1 `link_tx_regs` 0x80, 2 `link_rx_regs` 0x100, 4
  `link_gen_regs` 0x200, 5 `ad9744_ctrl_regs` 0x240, 7 `board_ctrl_regs` 0x300 — all mask
  0xFFFFFFC0 on 0x40 windows; slave 6 `ad9744_stream_gen_regs` 0x280 (mask 0xFFFFFF80) on an
  **0x80** window (a free-running sine + the phase-increment statistics);
- slave 3 `link_stats_regs` (0x180, mask 0xFFFFFF80) on the one **0x80** window (~26 regs).
An address outside a window is a crossbar bus error; an unmapped word inside a map is a Cheby
`bus-error`; both report as STATUS 0x01.

Each map is a Cheby RMM (`x-hdl: busgroup + bus-error`) decoding `wb_i.adr(5 downto 2)`
(0x40 maps) / `adr(6 downto 2)` (`link_stats`). The crossbar doesn't translate ADR (each slave
sees the full bus address); the offset decode works only because every base is
0x40/0x80-aligned, so **no BASE_ADDR subtraction** is done in RTL. The generated RMM is
**passive**: it exposes flat `<REG>_<FIELD>_o` write outputs / `<REG>_i` read inputs;
`uart_frame_tx`/`uart_frame_rx`/`link_stats`/`signal_gen` own the counter/status logic, all
in `sys_clk`. The **TX payload** regs (`FREQ`/`AMPL_LO/HI`/`DC_LO/HI`/`DATA_LO/HI`/`TRIG`)
live in the **generator map** (`link_gen_regs`), crossed into clk_tx (no payload CDC). The
**RX payload** is not surfaced as a system register: `uart_frame_rx` exposes
`data_lo_o`/`data_hi_o` only to `link_stats` + `freq_ext_i` (see *Full signal path*). Read
registers are self-consistent counters sampled in `sys_clk`. `autoclear` gives
`TRIG.trig`/`ERR_CTRL.trigger`/`link_stats_regs.RST.rst` a 1-cycle pulse.

- **STATUS** split by owner (TX `tx_busy` = streaming-started latch; RX
  `rx_lock`/`frame_ok`/`crc_err`/`frame_err`; gen `streaming`).  The TX baud is **fixed** by
  the always-on child (0x10000); only the RX map owns a BAUD reg (preset 0x10000 = 2¹⁶).
- **`RX_SEQ`** (last CRC-valid sequence) + **`LOST_CNT`** (forward gap < 32768; wrap 0 or
  duplicate/backward gap ignored) managed inside `uart_frame_rx` (clk_rx), crossed to sys_clk.
  `LOST_CNT` is the designed per-frame loss measure (best at low/moderate drop; under-counts
  under heavy corruption). A corrupted `SEQ` is a genuine CRC error, so it never skews the
  accounting.
- **`STAT_RST`** (RX map, autoclear pulse) clears all RX stats without touching the
  transmitter; crossed to clk_rx via `synchro_pulse` for sequence/loss, so the set resets
  consistently.
- **`link_stats`** is a **passive observer**: its only wires from `uart_frame_rx` are
  `data_lo_o`/`data_hi_o` (→ `freq_ext_rx`, taken **signed**) and `rx_valid_o` — do **not**
  add another link. It's all in `sys_clk` (no CDC, no XDC entry). The 48-bit square is too
  wide for one 200 MHz cycle, so the **squarer is a multi-cycle shift-and-add** (one
  bit/cycle, 48 cycles). Accumulators are non-saturating (the 1-s window never overflows).
  There's **no divide/sqrt in RTL**; the host derives `avg=sum/count`,
  `std=sqrt(count·sum_sq−sum²)/count`.
- **Atomic cumulative read**: the cumulative window is live, so reading
  `CNT_CUM`/`SUM_CUM`/`SUMSQ_CUM` over the slow UART races. `SNAP` (0x1E4) latches the window
  into a shadow on **one clock edge** (deferred until the multi-cycle square settles);
  `*_CUM` return the frozen snapshot, accumulators keep running. `read_rx_stats` writes
  `STATS_SNAP=1` first; a bare read returns the last snapshot. Regenerate after editing
  `link_stats_regs.cheby`.
- **`ERR_CTRL`/`ERR_RATE`/`ERR_STAT`** (TX map) drive the `error_inject` block inside
  `uart_frame_tx` on the loopback; control/status cross `sys_clk → clk_tx` with the standard
  Colibri pattern (level `synchro` + `synchro_pulse`), so **no** new XDC entry. `ERR_STAT`
  bit31 latches `inj_done`; bits[23:0] count injections. Single-shot anchors the injected bit
  to `busy_o`'s rising edge (needs a frame to start after arming); use `cont` for the
  already-running always-on stream.

`mbf_serial_nco_client.py` derives its whole map from `software/generated/<name>.py` (all eight
maps) — it doesn't hard-code offsets. `STATUS` appears in both the TX and RX maps, so reference
it map-qualified (`LINK_TX_REGS_STATUS`/`LINK_RX_REGS_STATUS`, aliases `STATUS_TX`/`STATUS_RX`);
the RX BAUD divider is `BAUD_RX` (`LINK_RX_REGS_BAUD`).  The TX map no longer owns a BAUD,
auto_loop or FRAME_TX_CNT register (the always-on child has a fixed baud and always loops).

## Probes / verification

Sanity-check with `mbf_serial_nco_client.py` (TCP to the Pi `regio_server`). No automated tests.
The CP2103 is `/dev/ttyUSBx` on the Pi — if no response try the other one. `link_monitor.py`
opens a fresh connection per refresh, so it doesn't monopolise the **single-connection**
`regio_server`. The `r` key writes `STAT_RST=1` (resets the RX statistics).

## Reusable primitives

The project's own blocks have **no Xilinx primitive or IP dependency** and can be copied
into another project as-is (together with the `ip-cores` submodules):

| module | path | notes |
|---|---|---|
| `crc16_ccitt` | `rtl/crc/crc16_ccitt.vhd` | bit-serial CRC-16/CCITT LFSR (check `0x29B1`) |
| `uart_frame_tx` | `rtl/link_tx/uart_frame_tx_wrapper.vhd` | wrapper (register slave + error injector) around the always-on folder child; fixed baud, live-payload loop, per-frame SEQ |
| `uart_frame_rx` | `rtl/link_rx/uart_frame_rx.vhd` | UART recovery + frame reassembly + CRC check + SEQ extraction |
| `link_stats` | `rtl/link_stats/link_stats.vhd` | received-payload statistics (data rate, avg/min/max/std, per-second + cumulative) |
| `signal_gen` | `rtl/link_gen/signal_gen.vhd` | waveform source for the TX (manual / DC / sine), fed straight into `uart_frame_tx` |
| `board_ctrl` | `rtl/board_ctrl/board_ctrl.vhd` | on-board fan PWM (8-bit duty, default 50%) + user LED driver (heartbeat + frame activity) + measured `clk_tx`/`clk_rx` frequency |

`crc16_ccitt`, `uart_frame_tx`, `uart_frame_rx`, `error_inject`, `clocking`, `signal_gen`,
`board_ctrl` have no vendor primitive/IP dependency. Each register-controlled module
(`rtl/link_tx`, `rtl/link_rx`, `rtl/link_gen`) is **self-contained**: a single `uart_frame_*`
/ `signal_gen` entity owns its Cheby register slave, its sys↔clk crossing (when relevant) and
the datapath. The **payload data plane is external**: `signal_gen` (clk_tx) drives the TX
wrapper's `data_i`/`data_valid_i` (the always-on wrapper always reports ready, so the source
is never back-pressured); `uart_frame_rx` outputs the received payload on
`data_lo_o`/`data_hi_o` in sys_clk.
- `board_ctrl` (`sys_clk`; no new XDC/clock-group entry): a free-running 13-bit counter gives
  the **~24.4 kHz fan PWM** (`fan_pwm_o` high while `counter < duty*32`; `FAN_PWM.duty` 0..255
  on the 8192-cycle period, `0x80` = exactly 50%, reset preset). It drives the two LEDs
  (`led(0)` ~1 Hz heartbeat, `led(1)` toggles per received frame). The fan tach (`U22`) isn't
  read. It also owns the **`CLK_TX_FREQ`/`CLK_RX_FREQ`** registers (offset `0x04`/`0x08`):
  it instantiates `frequency_measure`, which wraps `colibri.frequency_counter` to sample the
  async `clk_tx`/`clk_rx` against `sys_clk` (the counter handles the CDC internally, so this
  adds no crossing to the map).
- `signal_gen` drives `uart_frame_tx` over the clk_tx `data_i`/`data_valid_i`/`tx_ready_o`
  handshake; `FREQ` is the 2³² phase increment (host computes it from Hz + frame rate,
  `FREQ = f_sine·2^32 / frame_rate` with
  `frame_rate = f_clk_tx / (64 + 110·2^19 / baud_div)` — 64 = CRC fold, 110 = 11 bytes × 10
  UART bits — using the measured `CLK_TX_FREQ` and the fixed baud divider `0x10000`). The
  sine is a pipelined `gc_cordic_top`, so the datapath is **purely shift-and-add — no LUT, no
  `/K` or amplitude·sin multiply**; the host writes `AMPL = amplitude/K` (K ≈ 1.6467) and
  `AMPL_HI` contributes only its low 16 bits. In sine mode `DC` adds a signed 48-bit offset
  (`sample = AMPL·sin(phase)+DC`), so `dc` and `sine --offset` share the bias concept.
  Samples are requested only on frame boundaries, hiding the `g_ITERATIONS+1` latency. **Do
  not** reintroduce a LUT or gain/amplitude multiply on the FPGA.
- `crc16_ccitt` loads the `CRC_INIT` seed via `crc_load` (1-cycle pulse). `clocking.vhd` uses
  `MMCME2_BASE`'s `CLKOUT0_DIVIDE_F` (a `real`) and has no `CLKOUT4B/5B/6B` ports.
- CDC multi-clock-FIFO primitives are in the `colibri` submodule (`cc_fifo`, `synchro_pulse`),
  compiled into a dedicated VHDL-2008 `colibri` library.

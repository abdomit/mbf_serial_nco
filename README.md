# mbf_serial_nco — an extra NCO for the DLS-MBF, over a UART link

`mbf_serial_nco` turns the Xilinx **KC705** (`XC7K325T-2FFG900C`) into an extra
**numerically-controlled oscillator (NCO)** for the Diamond Light Source multi-bunch
feedback (**DLS-MBF**) system. On a single wire the DLS-MBF streams a **48-bit payload**
as a burst of UART bytes with a **CRC-16/CCITT** frame check, which the KC705 turns into a
sine on an **AD9744** DAC mezzanine. The design is built headlessly (`hdlmake` + Vivado
batch) and driven from a host over the on-board USB-UART.

> This README is for **users** of the design. If you are modifying the RTL, see
> [`AGENTS.md`](AGENTS.md); the complete register map is in
> [`doc/register-map.md`](doc/register-map.md).

## What it does

- Receives the DLS-MBF **single-wire UART-frame link** and drives an **AD9744** DAC.
- The DAC emits a **free-running sine** whose frequency **follows the received payload** by
  default, so the DLS-MBF controls the tone; you can bias its amplitude and add a frequency
  offset from the host.

## What you need

- Xilinx **KC705** (`XC7K325T-2FFG900C`).
- **AD9744-FMC-EBZ** 14-bit, 210 MSPS DAC on **FMC1 / HPC J22**. The KC705's FMC `VADJ`
  is set to **3.3 V**, so FMC user I/O is `LVCMOS33` (single-ended DAC data) / `LVDS`
  (differential). Pin map: [`doc/ad9744_fmc_ebz.md`](doc/ad9744_fmc_ebz.md).
- A **Raspberry Pi** host (micro-USB: FT2232H JTAG + CP2103 UART) providing the two TCP
  services (register + program). The hostname is `rpi_host` in [`config.yml`](config.yml).
- A single-wire cable from the **DLS-MBF output #5** to the USER SMA GPIO **link input**
  (`USER_SMA_GPIO_N`, J14).

> ⚠️ **The KC705 must be modified.** Set the FMC `VADJ` rail to **3.3 V** by changing
> resistor **R162 from 787 Ω to 500 Ω**. The factory default is 2.5 V; on the factory
> setting the FMC user I/O runs `LVCMOS25`, which does not give the AD9744 DAC interface
> (3.3 V CMOS, `VIH` min ≈ 2.0 V) enough logic-1 margin. Only use a board whose R162 has
> been changed (see [`doc/kc705.md`](doc/kc705.md#fmc-vadj-adjustable-vcco)).

Board description and pin map: [`doc/README.md`](doc/README.md).

## Configuration (`config.yml`)

[`config.yml`](config.yml) (repo root) is the single project configuration. It is a flat
`key: value` file, consumed by both the host tools and the RTL:

| key | value | meaning |
|---|---|---|
| `rpi_host` | `rasp-di-19` | Raspberry Pi hostname for the TCP services — register (`regio_server`, port 4000) and program (`fpga_prog_server`, port 4001). |
| `freq_rf` | `352374000` | The machine's main accelerating (RF) frequency, in Hz. The maximum 48-bit frequency code (`0xFFFFFFFFFFFF`) maps to this value; it is what converts the received code into a phase increment, and is baked into `rtl/board_config_pkg.vhd` (`C_FREQ_RF`) at build time. |
| `harmonic_number` | `992` | The machine's harmonic number — the "full-scale" value that the normalized frequency unit displays, so a full-scale frequency code shows as this harmonic in `link_monitor` / `output_ctrl`. |

Keep these in sync with the ADF4351 / DAC mapping the hardware is actually programmed to —
`config.yml` is the single source of truth. After changing `freq_rf`, regenerate the RTL
package with `./scripts/run.sh gen-board-config` (already a dependency of `hdlmake` /
`bitstream`).

## Quick start

```bash
# export the Vivado licence env vars (required on every build step)
export LM_LICENSE_FILE=1717@licsrv-el XILINXD_LICENSE_FILE=2100@licsrv-el

./scripts/run.sh setup          # local tools (.venv: hdlmake + cheby), local make, Vivado X11 deps
./scripts/run.sh gen-regmap     # (re)generate the Cheby register map RTL + software/generated/*.py
./scripts/run.sh hdlmake        # generate the synthesis Makefile in syn/vivado
./scripts/run.sh bitstream      # Vivado batch: synth -> place & route -> bitstream
./scripts/run.sh program        # stream the .bit to the FPGA (SRAM) over TCP; waits 20 s
```

Then install + start the Pi services once, and sanity-check the link:

```bash
sudo scripts/install_pi_services.sh
./software/host/mbf_serial_nco_client.py read IDENT     # -> 0x00545831 ("TX1")
./software/host/mbf_serial_nco_client.py freq           # measured clk_tx / clk_rx (Hz)
```

The bitstream lands at
`syn/vivado/mbf_serial_nco.runs/impl_1/mbf_serial_nco_top.bit`.

## Host tools

All host programs live under `software/host` and talk over **TCP** to the Pi `regio_server`
(default host from `config.yml` `rpi_host`, port 4000); each also takes
`--transport serial` (+ `--uart`) to go over the USB-UART directly. They derive their
register names and offsets automatically from the generated `software/generated/<name>.py`
constants.

| tool | purpose |
|---|---|
| [`mbf_serial_nco_client.py`](software/host/mbf_serial_nco_client.py) | register-aware CLI (`read`/`write`, `loop`, `gen`, `stats`, `dump`, `freq`, `dacphase`, `err`) |
| [`output_ctrl.py`](software/host/output_ctrl.py) | set the DAC amplitude / frequency offset |
| [`link_monitor.py`](software/host/link_monitor.py) | live dashboard (RX counters, payload stats, DAC block) |
| [`show_version.py`](software/host/show_version.py) | show the design version + source commit |

### Driving the DAC (`output_ctrl.py`)

The DAC is a **free-running sine** (`AMPL·sin(phase)+DC`) that always streams. Its frequency
**follows the received DLS-MBF link payload**, so the incoming link sets the tone;
`output_ctrl.py` biases the shape:

```bash
output_ctrl.py amplitude 0.5            # DAC amplitude, fraction of full scale
output_ctrl.py offset 4                 # normalized frequency offset added to the link code
```

For ADF4351 PLL programming and clock/data-delay tuning, see
`software/host/tools/` (`adf4351_prog.py`, `sweep_delay.py`).

## Raspberry Pi deployment

The build host reaches the FPGA over the Pi. Two systemd services, with udev-pinned device
nodes so the names stay stable across boots:

- `regio_server` — UART → TCP on **4000** (register service).
- `fpga_prog_server` — bitstream → `openFPGALoader` on **4001** (program service).

Install with `sudo scripts/install_pi_services.sh` (idempotent; copies the udev rules +
units and starts the services). It is **glue only** — the app itself is a git checkout of
this repo at `/home/pi/mbf_serial_nco`. On the Pi, check
`systemctl status regio_server fpga_prog_server` and
`ls -l /dev/mbf_serial_nco_uart /dev/mbf_serial_nco_jtag`.

## Documentation

- [`doc/register-map.md`](doc/register-map.md) — the complete UART register map (8 slaves).
- [`doc/README.md`](doc/README.md) — board / mezzanine hardware and pin maps.
- [`AGENTS.md`](AGENTS.md) — implementation detail, clock-domain crossings, build gotchas.

## License

This project is licensed under the **CERN Open Hardware Licence Version 2 - Weakly
Reciprocal** (`CERN-OHL-W-2.0+`). The full text is in
[`LICENSE`](LICENSE). The `ip-cores/` submodules (`general-cores`, `colibri`) are pinned
third-party libraries that retain their **own** licences.

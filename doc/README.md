# mbf_serial_nco — hardware documentation

This folder documents the **physical hardware** used by the `mbf_serial_nco` project. It is
complementary to `README.md` (user guide / host tools), [`register-map.md`](register-map.md)
(the register map) and `AGENTS.md` (agent-specific build & CDC gotchas): the design and
register documents describe *what the design does*; these documents describe *the boards it
runs on*.

## Hardware inventory

| Board | Role | Connection | Doc | Status |
|---|---|---|---|---|
| **KC705** (`XC7K325T-2FFG900C`) | FMC carrier | — | [`kc705.md`](kc705.md) | in use |
| **AD9744-FMC-EBZ** | 14-bit, 210 MSPS TxDAC mezzanine | `FMC1` / HPC `J22` (recommended) | [`ad9744_fmc_ebz.md`](ad9744_fmc_ebz.md) | in use |
| **CERN FMC DIO5** (`fmc-dio-5chttla`) | 5-channel digital I/O mezzanine | `FMC2` / LPC `J2` (reserved) | [`dio5_fmc.md`](dio5_fmc.md) | later (stub) |
| FMC (VITA 57.1) standard | connector / signal framework | — | [`fmc.md`](fmc.md) | reference |

## Board stack

```
+------------------------------------------------------+
| KC705  (XC7K325T-2FFG900C)                           |
|                                                      |
|   sys_clk  = U6 SiT9102 200 MHz  -> MMCM A -> clk_tx  |
|   user_clk = U45 Si570 156.25 MHz-> MMCM B -> clk_rx  |
|                                                      |
|   +----------------+       +-----------------+       |
|   | FMC1 / HPC J22 |       | FMC2 / LPC J2   |       |
|   +-------+--------+       +--------+--------+       |
+-----------+--------------------------+--------------+
            |                          |
      +-----+------+            +------+------+
      | AD9744-FMC |            | CERN FMC    |
      | -EBZ (DAC) |            | DIO5 (later)|
      +------------+            +-------------+
```

The KC705 is the only FPGA in the design; `mbf_serial_nco` uses the two on-board
oscillators, the CP2103 USB-UART and the two user LEDs — all described in
[`kc705.md`](kc705.md). The DAC and DIO5 are **mezzanine** cards that plug into the
two FMC connectors and are driven by the FPGA over the FMC user I/O (`LA` / `HA`
lines at the 3.3 V `VCCO` of the FMC banks, since the KC705 `VADJ` is set to 3.3 V).

## How the hardware maps onto the design

- **Clocks** — the two ~176.19 MHz clock domains (`clk_tx`, `clk_rx`) are synthesised from
  U6/U45 in `rtl/clocking.vhd`; see [`kc705.md`](kc705.md) §Clocks.
- **Pin constraints** — `constraints/kc705.xdc` is authoritative for the on-board
  clocks, UART, LEDs and the AD9744 mezzanine (DAC data bus, ADF4351 SPI, `dac_clk`
  pair, all `LVCMOS33`/`LVDS_25` for the 3.3 V `VADJ` FMC banks); it will need
  extending only for the DIO5 when that is driven.
- **Host control** — the FPGA is programmed and its registers are driven over the
  FT2232H + CP2103 on the Raspberry Pi (`config.yml` → `rpi_host`); that is not a board feature
  of the KC705 itself but the way this project drives it.

## Related documents

- [`register-map.md`](register-map.md) — the full UART register map (all eight
  Cheby-generated register slaves).

## Vendor references (authoritative)

- KC705: Xilinx/AMD **UG810** *KC705 Evaluation Board for the Kintex-7 FPGA User
  Guide* (`docs.amd.com`, and the `Mouser` mirror).
- AD9744: Analog Devices **AD9744 datasheet** + **AD974x-FMC-EBZ User Guide** (ADI wiki).
- DIO5: Open Hardware Repository **fmc-dio-5chttla** project + GitLab wiki.
- FMC standard: ANSI/VITA 57.1-2008.

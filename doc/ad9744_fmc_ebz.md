# AD9744-FMC-EBZ mezzanine (14-bit, 210 MSPS TxDAC)

The **AD9744-FMC-EBZ** is an Analog Devices evaluation board for the **AD9744**
14-bit, **210 MSPS** TxDAC D/A converter, in **ANSI/VITA 57.1 FMC** form factor. In
this project it will be plugged into the KC705 **FMC1 / HPC (J22)** connector
(recommended) and driven directly by the FPGA over the parallel data bus, replacing
the ADI SDP-H1 host that the board is normally used with.

- **Device**: AD9744 (14-bit, 210 MSPS TxDAC, pin-compatible family AD9740/42/44/48).
- **Form factor**: FMC (VITA 57.1). The board uses an **LPC** mezzanine connector,
  which is mechanically compatible with both the KC705 HPC and LPC hosts.
- **Data interface**: **parallel** `DB[13:0]` (CMOS/LVTTL), latched on the DAC clock —
  **not** a JESD204 or LVDS-serial data interface.
- Reference: ADI **AD9744 datasheet** (Rev. C) and the **AD974x-FMC-EBZ User Guide**
  (ADI wiki *Evaluating the AD9740/AD9742/AD9744/AD9748*).

> **Pin map source.** The mezzanine FMC pins below were read off the AD9744-FMC-EBZ
> board, so they are the pins to use in `constraints/kc705.xdc`. The `FPGA pin` column
> is the KC705 `U1` pin from UG810 Table 1-28 (FMC1 / HPC `J22`). Re-check against the
> **AD9744-FMC-EBZ Rev B** schematic (`02-064131-01-b.pdf`) before final hardware use.

## Key specifications

| Parameter | Value |
|---|---|
| Resolution | 14-bit |
| Update rate | up to 210 MSPS |
| Input data | parallel `DB[13:0]`, twos-complement or straight binary |
| Clock | single-ended CMOS, up to 210 MHz (on-board ADF4351 or external J3/J4) |
| Supply | 2.7 V – 3.6 V (AVDD / DVDD / CLKVDD); powered from the FMC carrier |
| Full-scale current | 2 mA – 20 mA (set by `RSET`) |
| On-chip reference | 1.2 V bandgap |
| Output | complementary current `IOUTA`/`IOUTB`; transformer / resistor / single / differential configs |
| Interface to host | parallel (here the FPGA); normally ADI SDP-H1 + ACE/DPG |

## On-board clocking

The board can clock the DAC from either an on-board clock chip or an external signal
(selected by the 0-Ω resistor jumpers shown in the user guide):

| Option | Source | Note |
|---|---|---|
| On-board (default) | **ADF4351** PLL | Programmed through ACE software (SPI) |
| External | **J3 / J4** SMA | Split a high-frequency clock source with an SMA T; set ~16 dBm |

When the FPGA drives the DAC, the more common arrangement is to take the DAC clock
from the FPGA on a clock-capable FMC pin (or use the on-board ADF4351 and
synchronise data to it).

## Board configuration

- **Output**: single-ended by default; move the 0-Ω jumpers per the user guide table
  for differential or resistor-terminated output.
- **LEDs**: a **3.3 V power** LED and an **ADF4351 lock-detect** LED (both light when
  3.3 V is supplied and the clock chip is locked).

## Power / voltage compatibility (KC705 ↔ DAC)

The AD9744 digital interface is **3.3 V CMOS**: `VIH` min ≈ **2.0 V**, `VIL` max ≈
**0.8 V**, abs-max input ≈ `DVDD + 0.3 V` (≈ 3.6 V). The KC705 FMC I/O rides on the
`VADJ_FPGA` rail, which on this card is set to **3.3 V** (see
[`kc705.md`](kc705.md#fmc-vadj-adjustable-vcco)).

| KC705 FMC `VADJ` | FMC I/O standard / `VOH` | DAC `VIH` (2.0 V) | Result |
|---|---|---|---|
| **3.3 V** (this card) | `LVCMOS33`, `VOH` ≈ 3.3 V | 2.0 V | **clean** |

The KC705's `VADJ` has been set to **3.3 V** for the DAC interface, giving a
comfortable logic-1 margin and avoiding level-shifting. `VADJ` is configured on the
KC705 via the TI UCD9248 PMBus controller (see
[`kc705.md`](kc705.md#fmc-vadj-adjustable-vcco)). No overvoltage risk (3.3 V < abs-max
3.6 V).

## FMC pin map on KC705 FMC1 / HPC (J22)

The mezzanine FMC pins below were taken from the **AD9744-FMC-EBZ** board and map onto
the KC705 **FMC1 / HPC (J22)** connector (an LPC mezzanine fits the HPC host). The
`FPGA pin` column is the Kintex-7 `U1` pin from UG810 Table 1-28. The KC705 `VADJ` is
set to **3.3 V**, so the single-ended user I/O is **`LVCMOS33`** and the DAC clock pair
is a differential **`LVDS_25`** input (Bank 16 is a High-Range bank, which uses
`LVDS_25` for differential clock inputs — plain `LVDS` is HP-only).

### DAC data bus (`DB13..DB00`, FPGA → DAC)

The 14 data bits are single-ended **`LVCMOS33`**. Each bit uses one half of an LA
differential pair (`_P` or `_N`) as an independent single-ended line.

| DAC signal | FMC pin (J22) | Schematic net | FPGA pin (U1) | I/O standard |
|---|---|---|---|---|
| `DB13` | G09 | `FMC_HPC_LA03_P` | H26 | LVCMOS33 |
| `DB12` | G10 | `FMC_HPC_LA03_N` | H27 | LVCMOS33 |
| `DB11` | H10 | `FMC_HPC_LA04_P` | G28 | LVCMOS33 |
| `DB10` | C10 | `FMC_HPC_LA06_P` | H30 | LVCMOS33 |
| `DB09` | H11 | `FMC_HPC_LA04_N` | F28 | LVCMOS33 |
| `DB08` | D11 | `FMC_HPC_LA05_P` | G29 | LVCMOS33 |
| `DB07` | G12 | `FMC_HPC_LA08_P` | E29 | LVCMOS33 |
| `DB06` | H13 | `FMC_HPC_LA07_P` | E28 | LVCMOS33 |
| `DB05` | G13 | `FMC_HPC_LA08_N` | E30 | LVCMOS33 |
| `DB04` | H14 | `FMC_HPC_LA07_N` | D28 | LVCMOS33 |
| `DB03` | C11 | `FMC_HPC_LA06_N` | G30 | LVCMOS33 |
| `DB02` | D12 | `FMC_HPC_LA05_N` | F30 | LVCMOS33 |
| `DB01` | D14 | `FMC_HPC_LA09_P` | B30 | LVCMOS33 |
| `DB00` | D15 | `FMC_HPC_LA09_N` | A30 | LVCMOS33 |

### DAC clock (`REFCLK_P/N`, mezzanine → FPGA)

The board's **ADF4351** PLL produces the DAC clock and feeds it back to the FPGA on the
FMC **`CLK0_M2C`** clock-capable input pair (differential `LVDS`). This is the `dac_clk`
the DAC controller uses — a **mezzanine→carrier clock input**, not an FPGA output.

| Signal | FMC pin (J22) | Schematic net | FPGA pin (U1) | I/O standard | Direction |
|---|---|---|---|---|---|
| `REFCLK_P` | H4 | `FMC_HPC_CLK0_M2C_P` | D27 | LVDS_25 | DAC → FPGA |
| `REFCLK_N` | H5 | `FMC_HPC_CLK0_M2C_N` | C27 | LVDS_25 | DAC → FPGA |

> **Gotcha — the FPGA feedback clock is the ADF4351 *auxiliary* output.** The clock fed
> back to the FPGA on `CLK0_M2C` (measured by `ad9744_ctrl` as `DAC_CLK_FREQ`) is the
> ADF4351's **RF_OUTB (auxiliary)** output, **not** the main RF_OUTA that clocks the
> AD9744. The ADF4351 `R4` register therefore **must have the aux output enabled**
> (`DB8 = 1`). With `DB8 = 0` (ADI/ACE default and the original sample config) the DAC is
> clocked correctly but the FPGA never sees `dac_clk`, so `DAC_CLK_FREQ` reads `0` even
> when power, the on-board 10 MHz REFIN, the clock-source jumpers, the SPI wiring and the
> register math are all correct. Verified: `R4 = 0x00DC802C` (aux off)
> → `DAC_CLK_FREQ` 0 Hz; `R4 = 0x00CC816C` (aux on, `/16`, the shipped value) → 210.0 MHz. Keep `DB8 = 1` in every
> ADF4351 register set used with this design (see `software/host/tools/adf4351.yml`).

### ADF4351 programming (SPI, FPGA → mezzanine)

Single-ended **`LVCMOS33`**.

| Signal | FMC pin (J22) | Schematic net | FPGA pin (U1) | I/O standard |
|---|---|---|---|---|
| `ADF4351_CLK` | H7 | `FMC_HPC_LA02_P` | H24 | LVCMOS33 |
| `ADF4351_CS` | H8 | `FMC_HPC_LA02_N` | H25 | LVCMOS33 |
| `ADF4351_D` | H16 | `FMC_HPC_LA11_P` | G27 | LVCMOS33 |
| `ADF4351_LE` | G16 | `FMC_HPC_LA12_N` | B29 | LVCMOS33 |

### Management / straps (not FPGA user I/O)

| Signal | FMC pin (J22) | Note |
|---|---|---|
| `SCL` | C30 | `FMC_HPC_IIC_SCL` — management I²C, via the KC705 PCA9548 mux (not a direct FPGA U1 pin) |
| `SDA` | C31 | `FMC_HPC_IIC_SDA` — management I²C, same mux |
| `GA0` | C34 | `GA0 = 0 = GND` (mezzanine I²C address strap) |
| `GA1` | D35 | `GA1` (mezzanine I²C address strap; NC pad on the KC705) |

> Bit order is the AD9744 board's `DB13..DB00` (MSB→LSB). The LA pairs are used as
> independent single-ended lines, so no differential standard applies to the data
> bits — only the `REFCLK` pair is `LVDS_25` (Bank 16 is High-Range).

## Vendor references

- Datasheet: `https://www.analog.com/media/en/technical-documentation/data-sheets/AD9744.pdf`
- Eval user guide (ADI wiki): `https://wiki.analog.com/resources/eval/dpg/eval-ad9744`
- Schematic Rev B: `https://wiki.analog.com/_media/resources/eval/dpg/02-064131-01-b.pdf`
- Product page: `https://www.analog.com/en/products/AD9744.html`

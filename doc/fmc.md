# FMC (VITA 57.1) overview

The **FPGA Mezzanine Card (FMC)** standard (ANSI/VITA 57.1-2008) defines how a
**base board** (carrier, here the KC705) connects to **mezzanine** cards (the
AD9744-FMC-EBZ DAC, the CERN DIO5) through a defined pin grid. This page is a quick
reference for the terminology used in the other docs.

## Connector types

| Type | Connector | Rows | User I/O | Used here |
|---|---|---|---|---|
| **HPC** (high pin count) | 400-pin | A–K | 160 user (116 SE / 58 diff; 34 `LA` + 24 `HA`) | KC705 FMC1 (J22) |
| **LPC** (low pin count) | 160-pin | C, D, G, H | 68 user (34 `LA`), plus some shared HPC lines | KC705 FMC2 (J2); AD9744 & DIO5 mezzanines |

An **LPC mezzanine plugs into either an HPC or an LPC host**; an HPC mezzanine only
fits an HPC host. That is why the LPC AD9744-FMC-EBZ can go on the KC705 HPC (J22) or
LPC (J2).

## Main signal groups

- **LA_xx** — "low pin count" user I/O (40 lines; `LA00`–`LA33` pairs, some `_CC`
  clock-capable). The primary general-purpose bus.
- **HA_xx** — "high pin count" additional user I/O (only on HPC, 24 pairs).
- **CLK0_M2C / CLK1_M2C / GBTCLK0_M2C** — mezzanine→carrier clock inputs (into the
  FPGA). `_CC` pins are clock-capable.
- **DPxx / GBTx** — gigabit transceiver lanes (carrier↔mezzanine serial, GTX on the
  Kintex-7).
- **I2C** — `FMC_*_IIC_SCL` / `FMC_*_IIC_SDA` (mezzanine management bus).
- **State / present** — `FMC_*_PRSNT_M2C_B` (card present), `GA0/GA1` (address),
  `PG` (power-good), `FMC_*_TCK/TDI/...` (JTAG).
- **Power** — `3V3`, `12P`, `VPWR`/`VADJ` (VADJ = the adjustable carrier I/O supply).

## I/O standard / VCCO

The FMC **user I/O** (LA/HA/clock) is referenced to the carrier's **VCCO** for the
bank the connector is wired to. On the **KC705** that is the **`VADJ`** rail, which on
this card is set to **3.3 V** (see [`kc705.md`](kc705.md#fmc-vadj-adjustable-vcco)).
The FMC user I/O standard must match the selected VCCO: **LVCMOS33** at 3.3 V (for
differential pairs use the LVDS_25 LVDS25 family whichever VCCO).

## Practical notes for this project

- Assign the DAC data bus (14 lines) and its clock to a contiguous, clock-capable
  set of `LA` pins on whichever FMC is used, and mark those pins in
  `constraints/kc705.xdc` as **`LVCMOS33`** (VADJ = 3.3 V on this card).
- Reserve the FMC2 / LPC (J2) connector for the DIO5 to keep the larger HPC (J22)
  available for the DAC and future I/O.
- The mezzanine `_N`/`_P` pins may be used as independent single-ended lines, but keep
  within the `VCCO`/IO-standard limit.

# CERN FMC DIO5 (fmc-dio-5chttla) — STUB

> **Status: to be completed.** This board will be added later; the entry below is a
> stub with the identity and known facts only. Fill in the FMC pin map, channel/clock
> pinout, and design notes when the card is integrated.

## Identity

The **fmc-dio-5chttla** is a **5-channel digital I/O** module in **FMC** form factor
from the **Open Hardware Repository (OHWR)**, originally designed at **CERN** to test
**White Rabbit** functionality as part of the SPEC demonstration package. Distributed
under the **CERN Open Hardware Licence**; commercialised by **Seven Solutions**.

## Known facts

- 5 digital I/O channels on **LEMO** connectors.
- Each single-bit port configurable **individually as input or output**.
- I/O bandwidth up to **200 MHz**; **programmable 50-Ω input** termination.
- FMC mezzanine, plugs into a carrier (KC705 FMC2 / LPC J2 is the reserved slot).

## Links

- Project page: `https://ohwr.org/projects/fmc-dio-5chttla/`
- GitLab wiki: `https://gitlab.com/ohwr/project/fmc-dio-5chttla/-/wikis`
- Vendor (Seven Solutions): `https://store.sundance.com/product/rfm-diotloc2432-5-5vl/`

## TODO (fill in later)

- [ ] FMC connector type / pin mapping (channel ↔ FMC pin ↔ FPGA pin).
- [ ] Clock & trigger routing (the board is designed to carry an external
      clock / trigger for White Rabbit).
- [ ] I/O standard / VCCO on the KC705 FMC2 (`VADJ` is set to 3.3 V, so `LVCMOS33` /
      `LVDS`).
- [ ] How the DIO5 is used in this project (external clock/trigger for the DAC /
      link, or test points).

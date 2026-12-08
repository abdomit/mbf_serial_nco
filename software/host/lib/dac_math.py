"""Shared AD9744 stream-generator conversion math.

`output_ctrl.py` (which sets/shows the amplitude and frequency offset) and
`link_monitor.py` (which shows the DAC output block) convert between the raw
register values and the human-facing amplitude (relative 0..1) / frequency
(normalized) units.  `tools/dac_stream_gen.py` (`rel_to_seed`, `FULL_SCALE`) and
`tools/tx_gen.py` (`assemble48`) also draw on this module.  Centralised here so a
change to the normalisation/gain math cannot silently diverge the tools.

The amplitude/offset mapping is tied to the project config (config.yml): the
frequency `FREQ_RF` and `harmonic_number` come from `host_config`, which is what
the RTL (`ad9744_stream_gen`) uses for its code->phase-increment scaling, so the
host display and the FPGA can never disagree.
"""

from host_config import harmonic_number, freq_rf  # noqa: E402


K_CORDIC   = 1.6467602581        # gc_cordic_top intrinsic gain
FULL_SCALE = 2 ** 31 - 1         # full scale of the signed 32-bit CORDIC domain
CODE_MASK  = (1 << 48) - 1       # mask to the unsigned 48-bit code
TWO_48     = 1 << 48             # phase-accumulator modulus
DAC_CLK_NOM = 210_000_000        # nominal dac_clk (ADF4351 REFCLK), Hz


def assemble48(hi, lo):
    """Combine a 16-bit high + 32-bit low word into a 48-bit value."""
    return ((hi & 0xFFFF) << 32) | (lo & 0xFFFFFFFF)


def sign48(v):
    """Interpret a 48-bit value as signed (bit 47 = sign)."""
    v &= CODE_MASK
    return v - TWO_48 if v & (1 << 47) else v


def rel_to_seed(rel):
    """Relative amplitude 0..1 -> CORDIC x0 seed (the raw AMPL register value).

    A relative amplitude r maps to a physical peak A = r * FULL_SCALE.  The
    CORDIC's intrinsic gain K means the x0 seed = A / K, so the FPGA produces
    the peak A with no gain multiply.  The seed is clipped to the signed 32-bit
    window the datapath feeds the CORDIC.  Returns (seed, r).
    """
    r = max(0.0, min(1.0, float(rel)))
    a = round(r * FULL_SCALE)
    seed = round(a / K_CORDIC)
    seed = max(-(2 ** 31 - 1), min(2 ** 31 - 1, seed))
    return seed, r


def seed_to_rel(seed48):
    """Signed CORDIC seed (48-bit) -> relative amplitude 0..1."""
    return (sign48(seed48) * K_CORDIC) / FULL_SCALE


def norm_to_code(norm):
    """Normalized frequency offset -> unsigned 48-bit code.

    The offset is scaled against the full-scale normalized value (config.yml
    `harmonic_number`, default 992): `raw = round(norm * 2^48 / harmonic_number)`,
    so `norm = 1` maps to `2^48 / harmonic_number`.  The result wraps mod 2^48
    (the same Nyquist wrapping the frequency code itself exhibits), so the
    full-scale `norm = harmonic_number` maps to `raw = 0`.
    """
    h = harmonic_number()
    if not h:
        return 0
    return int(round(norm * TWO_48 / h)) & CODE_MASK


def code_to_norm(code):
    """Unsigned 48-bit frequency code -> normalized frequency offset."""
    h = harmonic_number()
    if not h:
        return 0.0
    return ((code & CODE_MASK) * h) / TWO_48


def phase_to_norm(val, dac_clk):
    """Convert a phase-increment value (int or float) to the normalized unit.

    norm = freq_hz * harmonic_number / FREQ_RF, where freq_hz is derived from the
    phase_inc using the given `dac_clk` (the RTL's nominal DAC_CLK_FREQ_HZ, the
    same value it uses in its code->phase-increment scaling).  Using the nominal
    (not the measured) dac_clk keeps this consistent with the offset, which is a
    code in the same normalized space: adding an offset of N shifts the reported
    mean by exactly N.
    """
    h = harmonic_number()
    frf = freq_rf()
    if not h or not frf:
        return 0.0
    return (float(val) * dac_clk * h) / (float(TWO_48) * frf)

#!/usr/bin/env python3
"""Project configuration accessor.

Reads the flat `key: value` file `config.yml` at the repo root (one value per
line, '#' comments, no nesting) and exposes the shared parameters as functions:

    default_host()      -> str  : Raspberry Pi hostname (rpi_host)
    freq_rf()           -> int  : full-scale RF frequency of the 48-bit code (Hz)
    harmonic_number()   -> float: normalized display full-scale

Running the module prints one value for a shell (e.g. the Makefile and
program_fpga.sh need the hostname):

    python3 host_config.py host            # rpi_host
    python3 host_config.py freq_rf
    python3 host_config.py harmonic_number
    python3 host_config.py                 # all values

The file is parsed with the standard library only (no PyYAML dependency), so any
host tool can import this without extra deps.
"""

import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
# repo root = software/host/lib/ -> repo root (three levels up).
_CONF = os.path.join(_HERE, "..", "..", "..", "config.yml")


def _load():
    """Parse config.yml into {key: value} (strings).  Missing file/empty -> {}."""
    cfg = {}
    try:
        with open(_CONF) as fh:
            for raw in fh:
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                if ":" not in line:
                    continue
                key, _, val = line.partition(":")
                # trim an inline trailing comment and surrounding whitespace
                cfg[key.strip()] = val.split("#")[0].strip()
    except OSError:
        pass
    return cfg


def _value(key, default=None):
    cfg = _load()
    return cfg.get(key, default)


def default_host():
    """Raspberry Pi hostname, from config.yml (`rpi_host`), or '' if absent."""
    return _value("rpi_host", "")


def freq_rf():
    """Full-scale RF frequency (Hz) of the 48-bit frequency code."""
    try:
        return int(_value("freq_rf", 0) or 0)
    except ValueError:
        return 0


def harmonic_number():
    """Normalized display full-scale (the 'norm' unit max), default 992."""
    try:
        return float(_value("harmonic_number", 992.0) or 992.0)
    except ValueError:
        return 992.0


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]
    key = argv[0].strip().lower() if argv else ""
    known = {"host": default_host(), "rpi_host": default_host(),
             "freq_rf": freq_rf(), "harmonic_number": harmonic_number()}
    if key in known:
        print(known[key])
        return 0
    for name in ("rpi_host", "freq_rf", "harmonic_number"):
        print(f"{name}: {known[name]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

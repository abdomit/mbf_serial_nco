#!/usr/bin/env bash
# setup_env.sh : create the hdlmake/cheby Python venv for the mbf_serial_nco build.
#
# Creates a virtualenv at the repo root (overridable with VENV=) and installs
# `hdlmake` (drives the headless Vivado build) and `cheby` (regenerates the
# register map) by default.  Cheby is not on PyPI, so it is installed from
# github.com/tgingold-cern/cheby.
#
# Usage: scripts/setup_env.sh
set -euo pipefail

VENV="${VENV:-$(pwd)/.venv}"

echo "Creating venv at $VENV"
python3 -m venv "$VENV"           # idempotent (reuses an existing venv)

echo "Installing Python packages ..."
"$VENV/bin/pip" install --upgrade pip
"$VENV/bin/pip" install hdlmake
"$VENV/bin/pip" install git+https://github.com/tgingold-cern/cheby.git

echo "Done."
echo "  hdlmake : $VENV/bin/hdlmake"
echo "  cheby   : $VENV/bin/cheby"

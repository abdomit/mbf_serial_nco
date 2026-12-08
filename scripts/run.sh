#!/usr/bin/env bash
# run.sh : thin environment wrapper for the repo Makefile.
#
# The Makefile is the real driver; this script only (a) locates GNU make
# (system, else the project's .tools/make, bootstrapping it if needed) and
# (b) puts it on PATH so the make-on-make the Makefile performs (e.g. the
# internal `make` in the `bitstream` recipe) resolves too. Nothing else.
#
# It never touches ~/.bashrc / ~/.profile. Vivado's location and the deps
# paths live solely in the repo Makefile (VIVADO_BIN, VIVADO_DEPS_LIB).
#
# Usage: ./scripts/run.sh <make-target>
#        (e.g. setup | submodules | gen-regmap | hdlmake | bitstream | program | clean | git-clean)
#        Target list is in the Makefile header comment.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# --- GNU make --------------------------------------------------------------
MAKE_BIN="${MAKE:-}"
if [ -z "$MAKE_BIN" ]; then
  c="$ROOT/.tools/make/usr/bin/make"
  [ -x "$c" ] && MAKE_BIN="$c"
fi
if [ -z "$MAKE_BIN" ]; then
  MAKE_BIN="$(command -v make 2>/dev/null || true)"
fi
if [ -z "$MAKE_BIN" ]; then
  # Fresh clone with no system make: fetch a project-local one, then re-check.
  "$ROOT/scripts/setup_make.sh"
  MAKE_BIN="$ROOT/.tools/make/usr/bin/make"
fi
if [ -z "$MAKE_BIN" ] || [ ! -x "$MAKE_BIN" ]; then
  echo "error: GNU make not found." >&2
  echo "  Install it (sudo apt-get install make) or set MAKE=/path/to/make." >&2
  exit 1
fi

# Put make's directory on PATH so child `make` invocations resolve against it.
# This scope is process-local only (never touches shell startup files).
export PATH="$(dirname "$MAKE_BIN"):$PATH"

echo "make : $MAKE_BIN" >&2
exec "$MAKE_BIN" "$@"

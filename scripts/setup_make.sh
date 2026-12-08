#!/usr/bin/env bash
# setup_make.sh : install a project-local copy of GNU make.
#
# Downloads the Ubuntu `make` .deb (non-root) and unpacks it into
# .tools/make/ so the build does not depend on a system make being present.
# Mirrors scripts/setup_env.sh (.venv) and scripts/setup_vivado_deps.sh
# (.vivado-deps) as a project-local, gitignored dependency folder.
#
# Non-root safe: uses curl + dpkg -x (no apt, no sudo).
#
# Usage: scripts/setup_make.sh
#        MAKE_DIR=/path make setup            (override the folder)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAKE_DIR="${MAKE_DIR:-$ROOT/.tools/make}"
BIN="$MAKE_DIR/usr/bin/make"
URL="http://archive.ubuntu.com/ubuntu/pool/main/m/make-dfsg/make_4.3-4.1build2_amd64.deb"

if [ -x "$BIN" ]; then
  echo "GNU make already present at $BIN (skipping download)."
  exit 0
fi

mkdir -p "$MAKE_DIR"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fname="$(basename "$URL")"
echo "Fetching GNU make into $MAKE_DIR"
curl -fsSL -o "$tmp/$fname" "$URL"
dpkg -x "$tmp/$fname" "$MAKE_DIR"

echo "Done."
echo "  make : $BIN"

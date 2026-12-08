#!/usr/bin/env bash
# setup_vivado_deps.sh : create a project-local folder of the shared libraries
# Vivado needs to run headlessly (the X11 runtime), analogous to .venv.
#
# Vivado's `base` feature requires libX11.so.6 and its X11 dependency chain, but
# on a bare/headless server none of these are installed. Rather than require
# root or apt, this script downloads the matching Ubuntu .deb packages and
# unpacks them into a repo-local folder (VIVADO_DEPS). The build then sets
# LD_LIBRARY_PATH to that folder so Vivado finds them.
#
# The build tool `make` is NOT a Vivado runtime dependency and is expected to be
# available separately (see scripts/apt-deps.txt); this script covers only the
# system shared libraries Vivado needs at run time.
#
# Non-root safe: uses curl + dpkg -x (no apt, no sudo).
#
# Usage: scripts/setup_vivado_deps.sh
#        VIVADO_DEPS=/path make setup            (override the folder)
set -euo pipefail

VIVADO_DEPS="${VIVADO_DEPS:-$(pwd)/.vivado-deps}"
LIBDIR="$VIVADO_DEPS/usr/lib/x86_64-linux-gnu"
BASE="http://archive.ubuntu.com/ubuntu/pool"

# X11 runtime .deb packages Vivado needs. Pinned to Ubuntu noble (24.04).
# This mirrors scripts/apt-deps.txt (minus `make`).
DEBS=(
  # X11 core chain (required - libX11.so.6 + its deps; apt would NOT pull libbsd0)
  main/libx/libx11/libx11-6_1.8.7-1build1_amd64.deb
  main/libx/libxcb/libxcb1_1.15-1ubuntu2_amd64.deb
  main/libx/libxcb/libxcb-xkb1_1.15-1ubuntu2_amd64.deb
  main/libx/libxcb/libxcb-shm0_1.15-1ubuntu2_amd64.deb
  main/libx/libxau/libxau6_1.0.9-1build6_amd64.deb
  main/libx/libxdmcp/libxdmcp6_1.1.3-0ubuntu6_amd64.deb
  main/libb/libbsd/libbsd0_0.12.1-1build1_amd64.deb
  # X11 extension libs (loaded via Vivado's base feature)
  main/libx/libxext/libxext6_1.3.4-1build2_amd64.deb
  main/libx/libxrender/libxrender1_0.9.10-1.1build1_amd64.deb
  main/libx/libxtst/libxtst6_1.2.3-1.1build1_amd64.deb
  main/libx/libxi/libxi6_1.8.1-1build1_amd64.deb
  main/libx/libxfixes/libxfixes3_6.0.0-2build1_amd64.deb
  main/libi/libice/libice6_1.0.10-1build3_amd64.deb
  main/libx/libxcb/libxcb-render0_1.15-1ubuntu2_amd64.deb
  main/libx/libxcb/libxcb-shape0_1.15-1ubuntu2_amd64.deb
  main/libx/libxcb/libxcb-xfixes0_1.15-1ubuntu2_amd64.deb
)

# Idempotency: if the key libs are already present, skip the (slow) download.
if [ -e "$LIBDIR/libX11.so.6" ] && [ -e "$LIBDIR/libxcb.so.1" ] && [ -e "$LIBDIR/libbsd.so.0" ]; then
  echo "Vivado runtime deps already present at $VIVADO_DEPS (skipping download)."
  echo "  lib dir : $LIBDIR"
  echo "  set LD_LIBRARY_PATH=$LIBDIR when running Vivado (make bitstream does this)."
  exit 0
fi

mkdir -p "$VIVADO_DEPS"
echo "Building Vivado runtime deps in $VIVADO_DEPS"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

for path in "${DEBS[@]}"; do
  fname="$(basename "$path")"
  echo "  fetch $fname"
  curl -fsSL -o "$tmp/$fname" "$BASE/$path"
  dpkg -x "$tmp/$fname" "$VIVADO_DEPS"
done

echo "Done."
echo "  lib dir : $LIBDIR"
echo "  set LD_LIBRARY_PATH=$LIBDIR when running Vivado (make bitstream does this)."

#!/usr/bin/env bash
# install_pi_services.sh — install the mbf_serial_nco systemd services + udev rules on
# the Raspberry Pi that owns the FPGA's USB cable.
#
# GLUE ONLY: this copies the .rules and .service files into /etc and (re)starts the
# units.  It does NOT deploy the app code — that is assumed to already be a git
# checkout of this repo at $PI_APP_DIR (the units run the scripts directly from
# $PI_APP_DIR/software/target/, so no flat copy is needed):
#     $PI_APP_DIR/software/target/regio_server.py
#     $PI_APP_DIR/software/target/fpga_prog_server.sh
#     $PI_APP_DIR/software/target/fpga_program_helper.sh
#     $PI_APP_DIR/software/common/regio_lib.py   (resolved via ../common)
#
# Usage:
#   sudo ./scripts/install_pi_services.sh            # install
#   sudo ./scripts/install_pi_services.sh --dry-run  # print what would change
#
# Env overrides:
#   PI_APP_DIR  where the repo clone lives (default /home/pi/mbf_serial_nco)
#
# Idempotent: safe to re-run after a device re-number.
set -euo pipefail

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *)
      echo "unknown argument: $arg" >&2
      echo "usage: $0 [--dry-run]" >&2
      exit 1
      ;;
  esac
done

PI_APP_DIR="${PI_APP_DIR:-/home/pi/mbf_serial_nco}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UDEV_SRC="$REPO_ROOT/software/target/udev/99-mbf_serial_nco.rules"
SYSD_SRC="$REPO_ROOT/software/target/systemd"
UDEV_DST="/etc/udev/rules.d/99-mbf_serial_nco.rules"
SYSD_DST="/etc/systemd/system"

# Root is only required for a real install; --dry-run just reports.
if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
  echo "ERROR: must be run as root (sudo) to install to /etc/*" >&2
  exit 1
fi

# --- pre-flight ---------------------------------------------------------- #
for f in "$UDEV_SRC" \
         "$SYSD_SRC/regio_server.service" \
         "$SYSD_SRC/fpga_prog_server.service"; do
  [[ -f "$f" ]] || { echo "ERROR: missing $f" >&2; exit 1; }
done

echo "=== mbf_serial_nco Pi services (glue only) ==="
echo "  repo root : $REPO_ROOT"
echo "  app dir   : $PI_APP_DIR  (repo clone; NOT deployed by this script)"

# The units run the scripts from $PI_APP_DIR/software/target/, so warn loudly if the
# repo clone isn't there or the needed files are missing.
if [[ -d "$PI_APP_DIR" ]]; then
  missing=""
  for f in \
      "software/target/regio_server.py" \
      "software/target/fpga_prog_server.sh" \
      "software/target/fpga_program_helper.sh" \
      "software/common/regio_lib.py"; do
    [[ -e "$PI_APP_DIR/$f" ]] || missing="$missing $f"
  done
  if [[ -n "$missing" ]]; then
    echo "WARNING: repo clone is missing:$missing" >&2
    echo "         clone this repo to $PI_APP_DIR (pip install deps + make submodules) first." >&2
  fi
else
  echo "WARNING: repo clone $PI_APP_DIR does not exist; the units will fail to start." >&2
  echo "         clone this repo to $PI_APP_DIR yourself (out-of-band)." >&2
fi

# Confirm the Pi user is a member of the group the devices are restricted to.
if command -v groups >/dev/null 2>&1; then
  echo "  groups pi : $(groups pi 2>/dev/null || echo 'could not resolve')"
fi

# --- 1. copy files -------------------------------------------------------- #
# The units hardcode the repo clone in WorkingDirectory/ExecStart
# ($PI_APP_DIR/software/target/...).  Rewrite that path on copy so a PI_APP_DIR
# override is honoured everywhere (default /home/pi/mbf_serial_nco).  A bare cp would
# deploy units that still point at /home/pi/mbf_serial_nco when PI_APP_DIR is set.
install_udev() {
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "[dry-run] cp $UDEV_SRC -> $UDEV_DST"
    return
  fi
  cp -v "$UDEV_SRC" "$UDEV_DST"
}

install_service() {
  local src="$1" dst="$2"
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "[dry-run] sed 's|/home/pi/mbf_serial_nco|$PI_APP_DIR|g' $src -> $dst"
    return
  fi
  sed "s|/home/pi/mbf_serial_nco|$PI_APP_DIR|g" "$src" > "$dst"
  echo "installed $dst (app dir -> $PI_APP_DIR)"
}

install_udev
install_service "$SYSD_SRC/regio_server.service" "$SYSD_DST/regio_server.service"
install_service "$SYSD_SRC/fpga_prog_server.service" "$SYSD_DST/fpga_prog_server.service"

# --- 2. reload udev + systemd, enable the units --------------------------- #
if [[ $DRY_RUN -eq 1 ]]; then
  echo "[dry-run] udevadm control --reload-rules && udevadm trigger --subsystem-match=tty --subsystem-match=usb"
  echo "[dry-run] systemctl daemon-reload && systemctl enable --now regio_server fpga_prog_server"
else
  echo "=== udev ==="
  udevadm control --reload-rules
  # Scoped trigger: only re-process the tty + usb subsystems, enough for both nodes.
  udevadm trigger --subsystem-match=tty --subsystem-match=usb || echo "WARNING: udevadm trigger failed (rc=$?)" >&2
  echo "=== systemd ==="
  systemctl daemon-reload
  # Do not let a transient enable/start failure abort the run: report it and let the
  # status block below surface it, so a unit-parse error is visible not silent.
  systemctl enable --now regio_server fpga_prog_server \
    || echo "WARNING: systemctl enable/start failed (rc=$?); see 'systemctl status' below" >&2
fi

# --- 3. report ------------------------------------------------------------ #
echo
echo "=== stable device nodes ==="
if [[ $DRY_RUN -eq 1 ]]; then
  echo "[dry-run] ls -l /dev/mbf_serial_nco_uart /dev/mbf_serial_nco_jtag"
else
  ls -l /dev/mbf_serial_nco_uart /dev/mbf_serial_nco_jtag 2>/dev/null \
    || echo "(one/both nodes not present yet — check 'lsusb' and 'udevadm trigger', or re-plug the cable; udev creates them on attach)"
fi

echo
echo "=== systemd status ==="
if [[ $DRY_RUN -eq 1 ]]; then
  echo "[dry-run] systemctl status regio_server fpga_prog_server --no-pager"
else
  systemctl status regio_server fpga_prog_server --no-pager || true
fi

echo
echo "done.  From the build host, verify with:"
echo "  mbf_serial_nco_client.py read IDENT     (TCP 4000)"
echo "  make program                        (TCP 4001)"

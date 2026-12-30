#!/usr/bin/env bash
#
# 04-install-i915-sriov.sh
#
# Purpose:
#   Install the Intel i915 SR-IOV guest driver on an Ubuntu 24.04 amd64 VM.
#
# Usage:
#   sudo ./scripts/node/04-install-i915-sriov.sh check  (default, read-only)
#   sudo ./scripts/node/04-install-i915-sriov.sh apply  (prompts for confirmation)
#
# What this script does:
#   1) Reports the current kernel, DKMS installation and Intel render device.
#   2) Installs the Ubuntu HWE kernel, matching headers and DKMS build tools.
#   3) Verifies the pinned driver package and checks the build for the new kernel.
#   4) Preserves existing GRUB options and updates the target initramfs.
#
# Notes:
#   - Run inside the guest. Assign one Intel GPU virtual function in Proxmox.
#   - The HWE package includes headers. DKMS tracks future kernel updates.
#   - Reboot the VM manually when ready, then run check again.
#   - Update the version and SHA256 together when changing the driver release.
#   - https://github.com/strongtz/i915-sriov-dkms/blob/2026.11.26/docs/install-linux-guest.md

set -euo pipefail

readonly HWE_PACKAGE="linux-generic-hwe-24.04"
readonly DRIVER="i915-sriov-dkms"
readonly DRIVER_VERSION="2026.11.26"
readonly DRIVER_SHA256="42ede90b40f9c1526f69ef09d067af727a7cf748f98c02642dfcbb237139d58b"
readonly DRIVER_PACKAGE="${DRIVER}_${DRIVER_VERSION}_amd64.deb"
readonly DRIVER_URL="https://github.com/strongtz/${DRIVER}/releases/download/${DRIVER_VERSION}/${DRIVER_PACKAGE}"
readonly GRUB_FILE="/etc/default/grub.d/99-i915-sriov.cfg"
readonly GRUB_CONFIG="/boot/grub/grub.cfg"

MODE="check"
TARGET_KERNEL=""
TEMP_DIR=""

log() {
  printf '%s\n' "$1"
}

die() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

require_root() {
  if (( EUID != 0 )); then
    die "This script must be run with elevated privileges. Re-run it with sudo: sudo $0"
  fi
}

require_command() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
}

parse_arguments() {
  (( $# <= 1 )) || die "Usage: $0 [check|apply]"
  MODE="${1:-check}"
  case "$MODE" in
    check|apply) ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Usage: $0 [check|apply]" ;;
  esac
}

validate_node() {
  # shellcheck source=/dev/null
  . /etc/os-release
  [[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 && $(dpkg --print-architecture) == amd64 ]] ||
    die "This installer requires Ubuntu 24.04 on amd64."
  systemd-detect-virt --quiet --vm || die "Run this script inside a virtual machine."
  [[ -f "$GRUB_CONFIG" ]] || die "GRUB configuration missing: ${GRUB_CONFIG}"
}

find_target_kernel() {
  # The VM can still be running 6.8 after APT installs the HWE kernel.
  TARGET_KERNEL=$(find /boot -maxdepth 1 -name 'vmlinuz-*-generic' -printf '%f\n' | sort -V | tail -n 1)
  TARGET_KERNEL="${TARGET_KERNEL#vmlinuz-}"
  [[ -n "$TARGET_KERNEL" ]] || die "No Ubuntu generic kernel found in /boot."
}

print_summary() {
  local device render
  log ""
  log "  Node          : $(hostname)"
  log "  Mode          : ${MODE}"
  log "  Running kernel: $(uname -r)"
  log "  Newest kernel : ${TARGET_KERNEL}"
  log "  HWE package   : ${HWE_PACKAGE}"
  log "  Target driver : ${DRIVER}/${DRIVER_VERSION}"
  if command -v dkms >/dev/null 2>&1; then
    dkms status | awk -v driver="$DRIVER/" '
      index($0, driver) == 1 {print; found=1}
      END {if (!found) print "  DKMS          : driver not registered"}
    '
  else
    log "  DKMS          : not installed"
  fi

  for device in /sys/bus/pci/devices/*; do
    [[ -r "$device/vendor" && $(<"$device/vendor") == 0x8086 && $(<"$device/class") == 0x03* ]] || continue
    log "  Intel GPU     : ${device##*/}"
    for render in "$device"/drm/renderD*; do
      if [[ -c "/dev/dri/${render##*/}" && $(readlink "$device/driver") == */i915 ]]; then
        log "  i915 device   : /dev/dri/${render##*/}"
        return
      fi
    done
  done
  log "No active Intel i915 render device found."
}

confirm_continue() {
  local input
  log ""
  log "This installs the HWE kernel and guest driver, then updates GRUB."
  read -r -p "Continue with setup? [y/N]: " input || die "No confirmation received."
  [[ "$input" =~ ^[Yy]$ ]] || die "Setup aborted."
}

install_dependencies() {
  log "Installing the HWE kernel, headers and build tools..."
  apt-get update
  apt-get install -y "$HWE_PACKAGE" build-essential dkms wget ca-certificates
  find_target_kernel
  [[ "$TARGET_KERNEL" == 7.0.*-generic ]] || die "Expected Ubuntu 7.0 HWE, found ${TARGET_KERNEL}."
  [[ -f "/lib/modules/${TARGET_KERNEL}/build/Makefile" ]] || die "Missing headers for ${TARGET_KERNEL}."
}

driver_installed() {
  local status
  status=$(dkms status "${DRIVER}/${DRIVER_VERSION}" -k "$TARGET_KERNEL") || return 1
  [[ "$status" == *": installed"* ]]
}

install_driver() {
  local installed package
  installed=$(dpkg-query -W -f='${Status} ${Version}' "$DRIVER" 2>/dev/null || true)
  if [[ "$installed" != "install ok installed ${DRIVER_VERSION}" ]]; then
    log "Downloading ${DRIVER_PACKAGE}..."
    TEMP_DIR=$(mktemp -d)
    trap 'rm -rf -- "$TEMP_DIR"' EXIT
    package="${TEMP_DIR}/${DRIVER_PACKAGE}"
    wget -O "$package" "$DRIVER_URL"
    printf '%s  %s\n' "$DRIVER_SHA256" "$package" | sha256sum --check -
    apt-get install -y "$package"
  fi

  # Package installation may have built only for the running kernel.
  if ! driver_installed; then
    log "Building ${DRIVER} for ${TARGET_KERNEL}..."
    dkms install "${DRIVER}/${DRIVER_VERSION}" -k "$TARGET_KERNEL"
  fi
  driver_installed || die "DKMS did not install the driver for ${TARGET_KERNEL}."
  [[ $(modinfo -k "$TARGET_KERNEL" -n i915) == */updates/* ]] ||
    die "The DKMS i915 module is not selected for ${TARGET_KERNEL}."
}

render_grub_config() {
  cat <<'EOF'
# Managed by 04-install-i915-sriov.sh
for i915_arg in i915.enable_guc=3 module_blacklist=xe; do
  case " ${GRUB_CMDLINE_LINUX:-} ${GRUB_CMDLINE_LINUX_DEFAULT:-} " in
    *" $i915_arg "*) ;;
    *) GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:-} $i915_arg" ;;
  esac
done
unset i915_arg
EOF
}

grub_options() {
  awk -v image="/vmlinuz-$TARGET_KERNEL" '
    $1 == "linux" && index($2, image) {print; exit}
  ' "$GRUB_CONFIG"
}

validate_grub() {
  local option
  local -a options
  if [[ -e "$GRUB_FILE" || -L "$GRUB_FILE" ]]; then
    [[ -f "$GRUB_FILE" && ! -L "$GRUB_FILE" ]] || die "Expected a regular file: ${GRUB_FILE}"
    cmp -s "$GRUB_FILE" <(render_grub_config) || die "Refusing to overwrite an unmanaged file: ${GRUB_FILE}"
  fi

  # Never replace an existing blacklist or override a different GuC setting.
  read -r -a options <<< "$(grub_options)"
  for option in "${options[@]}"; do
    case "$option" in
      i915.enable_guc=3|module_blacklist=xe) ;;
      i915.enable_guc=*|module_blacklist=*) die "Review conflicting GRUB option: ${option}" ;;
    esac
  done
}

configure_boot() {
  local options
  log "Configuring GRUB and rebuilding initramfs for ${TARGET_KERNEL}..."
  if [[ ! -e "$GRUB_FILE" ]]; then
    mkdir -p /etc/default/grub.d
    render_grub_config > "$GRUB_FILE"
  fi
  update-initramfs -u -k "$TARGET_KERNEL"
  update-grub
  options=" $(grub_options) "
  [[ "$options" == *" i915.enable_guc=3 "* && "$options" == *" module_blacklist=xe "* ]] ||
    die "Missing GPU options in the GRUB entry for ${TARGET_KERNEL}."
}

main() {
  parse_arguments "$@"
  require_root
  require_command systemd-detect-virt
  validate_node
  find_target_kernel
  print_summary

  if [[ "$MODE" == "check" ]]; then
    return
  fi

  require_command apt-get
  require_command update-initramfs
  require_command update-grub
  validate_grub

  confirm_continue
  install_dependencies
  install_driver
  configure_boot

  log ""
  log "Driver installed for ${TARGET_KERNEL}. Reboot the VM when ready, then run sudo $0 check."
}

main "$@"

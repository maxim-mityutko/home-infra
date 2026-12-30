#!/usr/bin/env bash
#
# 02-microk8s-image-gc.sh
#
# Purpose:
#   Configure kubelet image garbage collection on one Ubuntu MicroK8s node.
#   Run after 01-initial-node-setup.sh on each worker or control plane node.
#
# Usage:
#   sudo ./scripts/node/02-microk8s-image-gc.sh check     (default, read-only)
#   sudo ./scripts/node/02-microk8s-image-gc.sh apply     (prompts for confirmation)
#   sudo ./scripts/node/02-microk8s-image-gc.sh rollback  (removes this policy)
#
# What this script does:
#   1) Checks MicroK8s version, current kubelet arguments and drop-in ownership.
#   2) Shows local disk usage and the proposed image retention settings.
#   3) On apply, configures kubelet to:
#      - Start collecting unused images at 75% image filesystem usage.
#      - Aim for 65% usage when enough unused images can be removed.
#      - Remove images unused for 168 hours even below the high threshold.
#   4) Backs up affected files under /var/snap/microk8s/common/ before changes.
#   5) Adds or removes the managed --config-dir argument and 80-image-gc.conf.
#   6) Restarts kubelite and attempts to restore the previous files if the
#      update, restart or initial service check fails.
#
# Notes:
#   - Requires root and MicroK8s 1.30+ for kubelet configuration drop-ins.
#   - Use the same defaults on every node. Reapplying an unchanged policy
#     skips the restart. Existing eviction thresholds are preserved.
#   - Kubelet performs cleanup asynchronously. Restarting it resets its image
#     age history. Rollback cannot recover images already garbage collected.
#   - A restart interrupts kubelet and, on control plane nodes, the local API
#     server. Running containers generally continue under containerd. A single
#     control plane can lose API access until kubelite recovers. The 10-second
#     service check does not guarantee Kubernetes readiness.
#   - Apply to one node at a time. Verify readiness and effective settings
#     from the control plane before continuing (replace NODE with its name):
#       kubectl get node NODE
#       kubectl get --raw /api/v1/nodes/NODE/proxy/configz | jq '.kubeletconfig |
#         {imageGCHighThresholdPercent,imageGCLowThresholdPercent,imageMaximumGCAge}'
#   - Check local free space with df -h / after the next collection cycles.

set -euo pipefail

readonly IMAGE_GC_HIGH_THRESHOLD="75"
readonly IMAGE_GC_LOW_THRESHOLD="65"
readonly IMAGE_MAXIMUM_GC_AGE="168h"
readonly MICROK8S_DIR="/var/snap/microk8s"
readonly KUBELET_ARGS="${MICROK8S_DIR}/current/args/kubelet"
readonly CONFIG_DIR="${MICROK8S_DIR}/common/home-infra-kubelet.d"
readonly CONFIG_ARG="--config-dir=${CONFIG_DIR}"
readonly CONFIG_FILE="${CONFIG_DIR}/80-image-gc.conf"
readonly MANAGED_HEADER="# Managed by 02-microk8s-image-gc.sh"
readonly KUBELITE_SERVICE="snap.microk8s.daemon-kubelite.service"

MODE="check"
MICROK8S_VERSION=""
CONFIG_ARG_COUNT=0
BACKUP_DIR=""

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
  (( $# <= 1 )) || die "Usage: $0 [check|apply|rollback]"
  MODE="${1:-check}"
  case "$MODE" in
    check|apply|rollback) ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Usage: $0 [check|apply|rollback]" ;;
  esac
}

render_policy() {
  cat <<EOF
${MANAGED_HEADER}
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
imageGCHighThresholdPercent: ${IMAGE_GC_HIGH_THRESHOLD}
imageGCLowThresholdPercent: ${IMAGE_GC_LOW_THRESHOLD}
imageMaximumGCAge: ${IMAGE_MAXIMUM_GC_AGE}
EOF
}

validate_node() {
  [[ -f "$KUBELET_ARGS" ]] || die "Kubelet arguments missing: ${KUBELET_ARGS}"
  exec 9<"${MICROK8S_DIR}/common"
  flock -n 9 || die "Another configuration run is active."

  MICROK8S_VERSION=$(LC_ALL=C snap list microk8s | awk 'NR == 2 {print $2}')
  if [[ "$MODE" != "rollback" ]]; then
    [[ "$MICROK8S_VERSION" =~ ^v?1\.([0-9]+)\. ]] && (( BASH_REMATCH[1] >= 30 )) ||
      die "MicroK8s 1.30 or newer is required."
  fi
}

validate_configuration() {
  local other_file
  CONFIG_ARG_COUNT=$(awk -v flag="$CONFIG_ARG" '$0 == flag {n++} END {print n+0}' "$KUBELET_ARGS")
  (( CONFIG_ARG_COUNT <= 1 )) || die "Duplicate --config-dir arguments."

  # CLI flags override drop-ins. Avoid silently installing an ineffective policy.
  if [[ "$MODE" != "rollback" ]] && awk -v flag="$CONFIG_ARG" '
    $0 != flag && /^[[:space:]]*--(config-dir|image-gc-high-threshold|image-gc-low-threshold)(=|[[:space:]]|$)/ {
      print
      conflict = 1
    }
    END {exit !conflict}
  ' "$KUBELET_ARGS"; then
    die "Review the conflicting arguments above in ${KUBELET_ARGS}."
  fi

  if [[ -d "$CONFIG_DIR" ]]; then
    other_file=$(find "$CONFIG_DIR" -name '*.conf' ! -path "$CONFIG_FILE" -print -quit)
    [[ -z "$other_file" ]] || die "Another policy shares the drop-in directory: ${other_file}"
  fi
  if [[ -e "$CONFIG_FILE" ]]; then
    [[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" && $(head -n 1 "$CONFIG_FILE") == "$MANAGED_HEADER" ]] ||
      die "Refusing to overwrite an unmanaged file: ${CONFIG_FILE}"
  fi
  if [[ "$MODE" == "rollback" ]]; then
    [[ "$CONFIG_ARG_COUNT" == 1 && -f "$CONFIG_FILE" ]] || die "No managed policy to remove."
  fi
}

print_summary() {
  log ""
  log "  Node          : $(hostname)"
  log "  MicroK8s ver  : ${MICROK8S_VERSION}"
  log "  Mode          : ${MODE}"
  log "  Kubelet args  : ${KUBELET_ARGS}"
  log "  Policy file   : ${CONFIG_FILE}"
  df -h "${MICROK8S_DIR}/common/var/lib/containerd"
  if [[ -f "$CONFIG_FILE" ]]; then
    log "Current policy on disk:"
    cat "$CONFIG_FILE"
  fi
  if [[ "$MODE" == "rollback" ]]; then
    log "Remove the managed policy and its --config-dir argument."
  else
    log "Proposed policy:"
    render_policy
  fi
  log ""
}

confirm_continue() {
  local input
  log "This change restarts ${KUBELITE_SERVICE}."
  log "Expect a kubelet interruption and a local API interruption on control plane nodes."
  read -r -p "Continue with ${MODE}? [y/N]: " input || die "No confirmation received."
  [[ "$input" =~ ^[Yy]$ ]] || die "Setup aborted."
}

backup_configuration() {
  BACKUP_DIR=$(mktemp -d "${MICROK8S_DIR}/common/image-gc-backup.XXXXXXXX")
  log "Backing up configuration to ${BACKUP_DIR}..."
  cp -p "$KUBELET_ARGS" "${BACKUP_DIR}/kubelet"
  if [[ -f "$CONFIG_FILE" ]]; then
    cp -p "$CONFIG_FILE" "${BACKUP_DIR}/policy"
  fi
}

restore_configuration() {
  trap - ERR INT TERM
  log "Update failed. Restoring configuration from ${BACKUP_DIR}..."
  cp -p "${BACKUP_DIR}/kubelet" "$KUBELET_ARGS"
  if [[ -f "${BACKUP_DIR}/policy" ]]; then
    cp -p "${BACKUP_DIR}/policy" "$CONFIG_FILE"
  else
    rm -f "$CONFIG_FILE"
  fi
  systemctl restart "$KUBELITE_SERVICE" || die "Recovery failed. Check ${KUBELITE_SERVICE}."
  die "Previous configuration restored. Check node readiness."
}

apply_policy() {
  log "Writing image garbage collection policy..."
  mkdir -p "$CONFIG_DIR"
  render_policy > "$CONFIG_FILE"
  if (( CONFIG_ARG_COUNT == 0 )); then
    # Keep the new argument on its own line even if the last newline is missing.
    if [[ -s "$KUBELET_ARGS" && -n $(tail -c 1 "$KUBELET_ARGS") ]]; then
      printf '\n' >> "$KUBELET_ARGS"
    fi
    printf '%s\n' "$CONFIG_ARG" >> "$KUBELET_ARGS"
  fi
}

remove_policy() {
  # Preserve unrelated changes made since the policy was first installed.
  log "Removing managed image garbage collection policy..."
  awk -v flag="$CONFIG_ARG" '$0 != flag' "${BACKUP_DIR}/kubelet" > "$KUBELET_ARGS"
  rm "$CONFIG_FILE"
}

restart_kubelite() {
  log "Restarting kubelite..."
  systemctl restart "$KUBELITE_SERVICE"
  sleep 10
  systemctl is-active --quiet "$KUBELITE_SERVICE"
}

main() {
  parse_arguments "$@"
  require_root
  require_command snap
  require_command systemctl
  require_command flock
  require_command awk
  require_command find
  require_command diff

  validate_node
  validate_configuration
  print_summary

  if [[ "$MODE" != "rollback" && "$CONFIG_ARG_COUNT" == 1 && -f "$CONFIG_FILE" ]] &&
      diff -q "$CONFIG_FILE" <(render_policy) >/dev/null; then
    log "Policy already configured. No restart required."
    return
  fi
  if [[ "$MODE" == "check" ]]; then
    log "Check complete. Run with apply to configure this node."
    return
  fi

  systemctl is-active --quiet "$KUBELITE_SERVICE" || die "Kubelite is inactive."
  confirm_continue
  backup_configuration

  # Inherit the error trap inside functions that write files or restart kubelite.
  set -E
  trap restore_configuration ERR INT TERM
  if [[ "$MODE" == "apply" ]]; then
    apply_policy
  else
    remove_policy
  fi
  restart_kubelite
  trap - ERR INT TERM

  log ""
  log "Kubelite is active. Verify node readiness and effective settings before continuing."
}

main "$@"

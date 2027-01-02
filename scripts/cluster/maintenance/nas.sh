#!/usr/bin/env bash
#
# nas.sh
#
# Purpose:
#   Stop and restore the Kubernetes workloads that depend on the NAS
#   during planned maintenance.
#
# Usage:
#   ./nas.sh
#   ./nas.sh <check|down|up> [options]
#
# Parameters:
#   check                     Validate applications, workload selectors,
#                             CNPG clusters and VMSingle without making changes.
#   down                      Stop phases 0 through 7, then verify in phase 8.
#   up                        Restore phases 7 through 0 in reverse order.
#   --context NAME            Kubernetes context (default: current context).
#   --argocd-namespace NAME   Argo CD namespace (default: argocd).
#   --timeout SECONDS         Wait limit per phase (default: 600 seconds).
#   -h, --help                Print usage and exit.
#
# What this script does:
#   1) With no arguments, prompts for the action and settings, shows a summary
#      and asks for confirmation before changes. An explicit action runs
#      without prompts. Every action performs a read-only preflight.
#   2) For down, disables auto-sync before stopping each application:
#      - Phase 0: Disable app-of-apps to prevent it from restoring child policies.
#      - Phase 1: Stop backup and automation.
#      - Phase 2: Stop media services.
#      - Phase 3: Stop applications, including both Karakeep StatefulSets.
#      - Phase 4: Stop smart home and networking services.
#      - Phase 5: Stop VictoriaLogs and pause VMSingle before scaling it down.
#      - Phase 6: Hibernate cnpg-vectorchord, then cnpg-default, one at a time.
#      - Phase 7: Stop RustFS after both databases have hibernated.
#      - Phase 8: Recheck all targets, wait for terminating pods across all
#                 namespaces and list PodDisruptionBudgets for review.
#   3) For up, enables auto-sync in reverse order, starting with RustFS.
#      It also wakes both CNPG clusters and resumes VMSingle reconciliation.
#      Argo CD restores replica counts. App-of-apps is enabled last.
#   4) Waits for each phase to finish before starting the next. Shutdown
#      requires pod removal and confirmed database hibernation. Restore
#      requires ready workloads. KEDA-managed apps may remain idle at zero.
#
# Examples:
#   ./nas.sh check
#   ./nas.sh down --timeout 900
#   ./nas.sh up --context homelab --argocd-namespace argocd
#
# Requirements:
#   - Bash, kubectl, jq 1.6+ and awk.
#   - A kubeconfig with access to the listed resources. Argo CD must support
#     spec.syncPolicy.automated.enabled and self-healing.
#
# Notes:
#   - Run down while storage is online. Run up after storage and nodes return.
#   - KEDA remains active. Requests can wake idle services during maintenance.
#   - Exit status 0 indicates success. A timeout, failed command or interruption
#     stops execution without rollback. Fix the issue and rerun the same action
#     with the same context. Each run reads live state and starts at phase 0
#     for down or phase 7 for up.

set -Eeuo pipefail

readonly DEFAULT_ARGOCD_NAMESPACE="argocd"
readonly DEFAULT_TIMEOUT=600
readonly APPLICATION_KIND="applications.argoproj.io"
readonly VMSINGLE="vmsingle.operator.victoriametrics.com/stack"
readonly CLUSTER_KIND="cluster.postgresql.cnpg.io"
readonly PHASES=(
  "Preparation"
  "Backup and Automation"
  "Media Services"
  "Applications"
  "Smart Home and Networking"
  "Monitoring"
  "Databases"
  "Storage Infrastructure"
  "Verification"
)

ACTION=""
KUBE_CONTEXT=""
ARGOCD_NAMESPACE="$DEFAULT_ARGOCD_NAMESPACE"
PHASE_TIMEOUT="$DEFAULT_TIMEOUT"
INTERACTIVE="false"
STAGE="preflight"
DEADLINE=0
APPLICATIONS=""

# Phase, Argo CD Application, namespace, then one or more targets.
# Keep both StatefulSets under the single Karakeep Application.
INVENTORY=$(cat <<'PLAN'
0 app-of-apps      -
1 borgmatic        backup       deploy/borgmatic
1 syncthing        backup       deploy/syncthing
1 openclaw         ai           deploy/openclaw
2 jellyseerr       media        deploy/jellyseerr
2 qbitmanage       media        deploy/qbitmanage
2 unpackerr        media        deploy/unpackerr
2 bazarr           media        deploy/bazarr
2 lidarr           media        deploy/lidarr
2 radarr           media        deploy/radarr
2 sonarr           media        deploy/sonarr
2 qbittorrent      media        deploy/qbittorrent
2 music-assistant  media        deploy/music-assistant
2 jellyfin         media        deploy/jellyfin
2 stash            media        deploy/stash
3 filebrowser      privacy      deploy/filebrowser
3 ignis            privacy      deploy/ignis
3 immich           privacy      deploy/immich-server
3 karakeep         privacy      sts/karakeep sts/karakeep-meilisearch
3 cloud-beaver     extras       deploy/cloud-beaver
3 code-server      extras       deploy/code-server
3 gitea            extras       deploy/gitea
3 meshcentral      extras       deploy/meshcentral
4 home-assistant   smart-home   deploy/home-assistant
4 frigate          smart-home   deploy/frigate
4 zigbee2mqtt      smart-home   deploy/zigbee2mqtt
4 omada            default      deploy/omada
5 victoria-logs    monitoring   deploy/vl-single
5 victoria-metrics monitoring   deploy/vmsingle-stack
6 cnpg-vectorchord default      cluster.postgresql.cnpg.io/cnpg-vectorchord
6 cnpg-default     default      cluster.postgresql.cnpg.io/cnpg-default
7 rustfs           rustfs       deploy/rustfs
PLAN
)

log() {
  printf '%s\n' "$1"
}

die() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

require_command() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
}

usage() {
  cat <<EOF
Usage:
  $0
  $0 <check|down|up> [options]

Run without arguments for interactive setup. Specifying an action skips prompts.

Actions:
  check                       Check applications and targets without making changes.
  down                        Stop workloads in phases 0-7 and verify in phase 8.
  up                          Restore workloads in phases 7-0.

Options:
  --context NAME              Kubernetes context (default: current context)
  --argocd-namespace NAME     Argo CD namespace (default: ${DEFAULT_ARGOCD_NAMESPACE})
  --timeout SECONDS           Timeout per phase (default: ${DEFAULT_TIMEOUT})
  -h, --help                  Show this help and exit.

Examples:
  $0 check
  $0 down --timeout 900
  $0 up --context homelab --argocd-namespace argocd
EOF
}

validate_namespace() {
  local namespace="$1"
  [[ ${#namespace} -le 63 && "$namespace" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
}

validate_timeout() {
  local timeout="$1"
  [[ "$timeout" =~ ^[1-9][0-9]*$ ]] && (( ${#timeout} <= 18 ))
}

parse_arguments() {
  while (( $# > 0 )); do
    case "$1" in
      check|down|up)
        [[ -z "$ACTION" ]] || die "Specify only one action."
        ACTION="$1"
        shift
        ;;
      --context|--argocd-namespace|--timeout)
        [[ -n "${2:-}" && "$2" != -* ]] || die "Missing value for $1."
        case "$1" in
          --context) KUBE_CONTEXT="$2" ;;
          --argocd-namespace) ARGOCD_NAMESPACE="$2" ;;
          --timeout) PHASE_TIMEOUT="$2" ;;
        esac
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown argument '$1'. Run $0 --help for usage."
        ;;
    esac
  done

  [[ -n "$ACTION" ]] || die "Specify an action: check, down or up."
  validate_namespace "$ARGOCD_NAMESPACE" || die "Invalid Argo CD namespace: ${ARGOCD_NAMESPACE}"
  validate_timeout "$PHASE_TIMEOUT" || die "Timeout must be a positive integer in seconds."
}

prompt_settings() {
  local input

  while true; do
    read -r -p "Select action (check/down/up): " input
    case "$input" in
      check|down|up)
        ACTION="$input"
        break
        ;;
      *) log "Enter check, down or up." ;;
    esac
  done

  read -r -p "Kubernetes context [${KUBE_CONTEXT}]: " input
  KUBE_CONTEXT="${input:-$KUBE_CONTEXT}"

  while true; do
    read -r -p "Argo CD namespace [${DEFAULT_ARGOCD_NAMESPACE}]: " input
    ARGOCD_NAMESPACE="${input:-$DEFAULT_ARGOCD_NAMESPACE}"
    if validate_namespace "$ARGOCD_NAMESPACE"; then
      break
    fi
    log "Invalid Kubernetes namespace."
  done

  if [[ "$ACTION" != "check" ]]; then
    while true; do
      read -r -p "Timeout per phase in seconds [${DEFAULT_TIMEOUT}]: " input
      PHASE_TIMEOUT="${input:-$DEFAULT_TIMEOUT}"
      if validate_timeout "$PHASE_TIMEOUT"; then
        break
      fi
      log "Timeout must be a positive integer in seconds."
    done
  fi
}

print_summary() {
  log ""
  log "Starting NAS maintenance with:"
  log "  Action            : ${ACTION}"
  log "  Kubernetes context: ${KUBE_CONTEXT}"
  log "  Argo CD namespace : ${ARGOCD_NAMESPACE}"
  if [[ "$ACTION" != "check" ]]; then
    log "  Phase timeout     : ${PHASE_TIMEOUT}s"
  fi
  log ""
}

confirm_continue() {
  local input
  read -r -p "Continue with ${ACTION}? [y/N]: " input
  [[ "$input" =~ ^[Yy]$ ]] || die "Maintenance aborted."
}

run_kubectl() {
  kubectl --context="$KUBE_CONTEXT" --request-timeout=30s "$@"
}

handle_error() {
  local rc="$1"
  local line="$2"

  if (( BASH_SUBSHELL == 0 )); then
    printf 'ERROR: Stopped during %s at line %s (exit %s).\n' "$STAGE" "$line" "$rc" >&2
  fi
  exit "$rc"
}

# Check the actual selector. Never let an empty selector match an entire namespace.
selector() {
  jq -er '
    .spec.selector |
    if (.matchLabels | length) == 0 or (.matchExpressions | length) > 0
    then error("Expected a non-empty matchLabels selector without expressions")
    else .matchLabels | to_entries | map("\(.key)=\(.value)") | join(",") end'
}

# Read the live policies before any mutation. A missing target aborts the run.
preflight() {
  local phase app ns targets resource

  # Snapshot policies for autosync so a normal restore changes only enabled.
  APPLICATIONS=$(run_kubectl -n "$ARGOCD_NAMESPACE" get "$APPLICATION_KIND" -o json | jq -c '
    [.items[] | {name:.metadata.name, policy:.spec.syncPolicy.automated,
                 deleting:.metadata.deletionTimestamp}]')
  while read -r phase app ns targets; do
    jq -e --arg app "$app" 'any(.[]; .name==$app and .deleting==null and
     (.policy==null or .policy.selfHeal==true or .policy.enabled==false))' <<<"$APPLICATIONS" >/dev/null ||
      die "Check $ARGOCD_NAMESPACE/$app - missing, deleting or selfHeal disabled"
    for resource in $targets; do
      if [[ "$resource" == "$CLUSTER_KIND/"* ]]; then
        run_kubectl -n "$ns" get "$resource" -o name >/dev/null
      else
        run_kubectl -n "$ns" get "$resource" -o json | selector >/dev/null
      fi
    done
  done <<<"$INVENTORY"
  run_kubectl -n monitoring get "$VMSINGLE" -o name
  run_kubectl get pods -A -o name >/dev/null
  if [[ "$ACTION" != up ]]; then
    run_kubectl get pdb -A -o name >/dev/null
  fi
  log "Preflight passed"
}

# Disable via enabled=false to preserve the rest of the policy. Remove the
# override on restore. The repo defines prune and selfHeal on all 32 apps.
autosync() {
  local app="$1"
  local action="$2"
  local patch state
  if [[ "$action" == down ]]; then
    patch='{"spec":{"syncPolicy":{"automated":{"enabled":false}}}}'
  elif jq -e --arg app "$app" 'any(.[]; .name==$app and .policy.selfHeal==true)' <<<"$APPLICATIONS" >/dev/null; then
    patch='{"spec":{"syncPolicy":{"automated":{"enabled":null}}}}'
  else
    # Also support a previous manual shutdown that removed the policy.
    patch='{"spec":{"syncPolicy":{"automated":{"enabled":null,"prune":true,"selfHeal":true}}}}'
  fi
  state=$(run_kubectl -n "$ARGOCD_NAMESPACE" patch "$APPLICATION_KIND/$app" --type=merge -p "$patch" -o json)
  # Detect a CRD that silently dropped "enabled", and drain any in-flight sync.
  while true; do
    jq -e --arg action "$action" '
      .spec.syncPolicy.automated as $p |
      if $action=="down" then $p.enabled == false
      else $p != null and $p.enabled != false and $p.selfHeal==true end
    ' <<<"$state" >/dev/null || die "$app did not retain the requested auto-sync policy"
    if [[ "$action" == up ]] || jq -e '
      .operation == null and (.status.operationState.phase != "Running") and
      (.status.operationState.phase != "Terminating")
    ' <<<"$state" >/dev/null; then
      break
    fi
    retry "Argo CD operation still active on $app"
    state=$(run_kubectl -n "$ARGOCD_NAMESPACE" get "$APPLICATION_KIND/$app" -o json)
  done
}

# Sleep for up to five seconds, sharing one deadline across the entire phase.
# The caller supplies the outstanding condition to report on timeout.
retry() {
  local remaining=$((DEADLINE - SECONDS))
  (( remaining > 0 )) || die "Timed out in $STAGE after ${PHASE_TIMEOUT}s. $*"
  log "Waiting - $*"
  sleep "$((remaining < 5 ? remaining : 5))"
}

# Only these five Deployments may legitimately have no pods after restore.
# Their Argo CD applications ignore /spec/replicas. Leave KEDA untouched.
on_demand() {
  case "$1" in
    stash|ignis|cloud-beaver|code-server|meshcentral) return 0 ;;
    *) return 1 ;;
  esac
}

# Set spec.paused on VMSingle/stack and check the returned value before scaling.
set_vm_pause() {
  local paused="$1"
  run_kubectl -n monitoring patch "$VMSINGLE" --type=merge -p "{\"spec\":{\"paused\":$paused}}" -o json |
    jq -e --argjson wanted "$paused" '(.spec.paused // false) == $wanted' >/dev/null ||
    die "Could not set $VMSINGLE paused=$paused"
}

# Return a diagnostic line for each outstanding target. A zero replica count
# alone is insufficient during termination. Check the actual pod list too.
inspect_target() {
  local app="$1"
  local ns="$2"
  local resource="$3"
  local object labels idle=false
  object=$(run_kubectl -n "$ns" get "$resource" -o json)
  if [[ "$resource" == "$CLUSTER_KIND/"* ]]; then
    labels="cnpg.io/cluster=$app"
  else
    labels=$(selector <<<"$object")
    if on_demand "$app"; then
      idle=true
    fi
  fi
  {
    printf '%s\n' "$object"
    run_kubectl -n "$ns" get pods -l "$labels" -o json
  } | jq -sr --arg mode "$ACTION" --arg target "$ns/$resource" --argjson idle "$idle" '
    def condition($name): any(.status.conditions[]?; .type==$name and .status=="True");
    def ready: .metadata.deletionTimestamp==null and .status.phase=="Running" and condition("Ready");
    def summary:
      .metadata.name + "=" +
      (if .metadata.deletionTimestamp then "Terminating"
       elif ready then "Ready" else ((.status.phase // "Unknown") + "/not-ready") end);
    if length != 2 or (.[1].items|type) != "array" then error("Invalid Kubernetes response") else . end |
    .[0] as $w | ($w.kind=="Cluster") as $db |
    # Completed CNPG backup jobs can remain after a successful shutdown.
    [.[1].items[] | select(($db and .metadata.deletionTimestamp==null and
        (.status.phase=="Succeeded" or .status.phase=="Failed") and
        any(.metadata.ownerReferences[]?; .kind=="Job")) | not)] as $pods |
    $w | .status as $s |
    (if $db then .spec.instances else .spec.replicas end) as $want |
    (if $db then ($s.readyInstances // 0) else ($s.readyReplicas // 0) end) as $n |
    (condition("cnpg.io/hibernation")) as $asleep |
    (if $db then
       if $mode=="down" then $asleep and .metadata.annotations["cnpg.io/hibernation"]=="on"
       else ($asleep|not) and condition("Ready") and $want>0 and $n==$want
            and .metadata.annotations["cnpg.io/hibernation"]!="on" end
     else
       ($s.observedGeneration // -1)>=.metadata.generation and
       (if $mode=="down" then $want==0 and ($s.replicas // 0)==0
        else ($want>0 or ($idle and $want==0)) and ($s.replicas // 0)==$want
          and $n==$want and ($s.updatedReplicas // 0)==$want
          and ($s.availableReplicas // 0)==$want
          and (.kind!="StatefulSet" or $s.currentRevision==$s.updateRevision)
        end)
     end) as $controllerOK |
    (if $mode=="down" then ($pods|length)==0
     else ($pods|length)==$want and all($pods[]; ready) end) as $podsOK |
    if $controllerOK and $podsOK and .metadata.deletionTimestamp==null then empty
    else "\($target) desired=\($want) ready=\($n)" +
         (if $db then " hibernated=\($asleep)" else "" end) +
         " pods=[\($pods|map(summary)|join(", "))]" end'
}

# Each pass checks the whole phase, including workloads ready on an earlier pass.
# A failing kubectl or jq must propagate, never look like an empty pod list.
wait_targets() {
  local wanted="$1"
  local phase app ns targets resource pending result
  while true; do
    pending=""
    while read -r phase app ns targets; do
      [[ "$wanted" == all || "$phase" == "$wanted" ]] || continue
      for resource in $targets; do
        result=$(inspect_target "$app" "$ns" "$resource")
        if [[ -n $result ]]; then
          pending+="  $result"$'\n'
        fi
      done
    done <<<"$INVENTORY"
    [[ -n $pending ]] || break
    retry $'\n'"${pending%$'\n'}"
  done
}

# CNPG shutdown is sequential in the checklist. Wait for the condition and
# the last database pod before annotating the second cluster.
wait_database() {
  local pending
  while true; do
    pending=$(inspect_target "$@")
    [[ -n $pending ]] || break
    retry "$pending"
  done
}

# Apply the requested action to one application and its space-separated targets.
# On restore the controllers own the replica counts. Never scale up directly.
change_app() {
  local app="$1"
  local ns="$2"
  local targets="$3"
  local resource
  log "  $app"
  if [[ "$ACTION" == down ]]; then
    autosync "$app" down
    if [[ "$app" == victoria-metrics ]]; then
      set_vm_pause true
    fi
    for resource in $targets; do
      if [[ "$resource" == "$CLUSTER_KIND/"* ]]; then
        run_kubectl -n "$ns" annotate "$resource" cnpg.io/hibernation=on --overwrite
        wait_database "$app" "$ns" "$resource"
      else
        run_kubectl -n "$ns" scale "$resource" --replicas=0
      fi
    done
  else
    if [[ "$app" == victoria-metrics ]]; then
      set_vm_pause false
    fi
    if [[ "$targets" == "$CLUSTER_KIND/"* ]]; then
      run_kubectl -n "$ns" annotate "$targets" cnpg.io/hibernation=off --overwrite
    fi
    autosync "$app" up
  fi
}

# Recheck policy after changes. Check for an in-flight operation on shutdown.
check_policies() {
  local wanted="$1"
  local names
  names=$(awk -v p="$wanted" 'p=="all" || $1==p {print $2}' <<<"$INVENTORY")
  run_kubectl -n "$ARGOCD_NAMESPACE" get "$APPLICATION_KIND" -o json | jq -e --arg names "$names" --arg mode "$ACTION" '
    .items | INDEX(.metadata.name) as $apps |
    ($names|split("\n"))[] as $name | $apps[$name] |
    .spec.syncPolicy.automated as $p |
    if . == null or .metadata.deletionTimestamp!=null then error("Missing/deleting " + $name)
    elif $mode=="down" then
      if $p.enabled==false and .operation==null and
          .status.operationState.phase!="Running" and .status.operationState.phase!="Terminating"
      then true else error("Auto-sync or operation still active on " + $name) end
    elif $p!=null and $p.enabled!=false and $p.selfHeal==true then true
    else error("Auto-sync not restored on " + $name) end' >/dev/null
}

# Apply the actions for one phase, then verify every target and auto-sync policy.
run_phase() {
  local number="$1"
  local phase app ns targets
  STAGE="Phase $number - ${PHASES[$number]}"
  DEADLINE=$((SECONDS + PHASE_TIMEOUT))
  log "$STAGE"
  while read -r phase app ns targets; do
    [[ "$phase" == "$number" ]] || continue
    change_app "$app" "$ns" "$targets"
  done <<<"$INVENTORY"
  wait_targets "$number"
  check_policies "$number"
  log "Phase ${number} complete"
}

# Recheck the full inventory after RustFS stops. List PDBs for manual review.
verify_down() {
  local terminating
  STAGE="Phase 8 - ${PHASES[8]}"
  DEADLINE=$((SECONDS + PHASE_TIMEOUT))
  log "$STAGE"
  # KEDA remains active. Catch any listed service that came back in a later phase.
  while true; do
    wait_targets all
    terminating=$(run_kubectl get pods -A -o json | jq -r '
        .items[] | select(.metadata.deletionTimestamp!=null) |
        "\(.metadata.namespace)/\(.metadata.name)"')
    [[ -n $terminating ]] || break
    retry "Terminating pods across all namespaces - $terminating"
  done
  check_policies all
  run_kubectl -n monitoring get "$VMSINGLE" -o json | jq -e '.spec.paused == true' >/dev/null ||
    die "$VMSINGLE is no longer paused"
  log "No terminating pods. Review the remaining disruption budgets below."
  run_kubectl get pdb -A
}

main() {
  local number

  if (( $# == 0 )); then
    INTERACTIVE="true"
  else
    parse_arguments "$@"
  fi

  require_command kubectl
  require_command jq
  require_command awk

  if [[ -z "$KUBE_CONTEXT" ]]; then
    KUBE_CONTEXT="$(kubectl config current-context)" || die "No current context. Specify --context NAME."
  fi
  if [[ "$INTERACTIVE" == "true" ]]; then
    prompt_settings
  fi
  [[ -n "$KUBE_CONTEXT" ]] || die "A Kubernetes context is required."

  trap 'handle_error "$?" "$LINENO"' ERR
  trap 'printf "Interrupted during %s. No rollback performed.\n" "$STAGE" >&2; exit 130' INT TERM

  print_summary
  preflight
  if [[ "$INTERACTIVE" == "true" && "$ACTION" != "check" ]]; then
    confirm_continue
  fi

  case "$ACTION" in
    check)
      log "Read-only check complete. No changes made."
      ;;
    down)
      for number in 0 1 2 3 4 5 6 7; do
        run_phase "$number"
      done
      verify_down
      log "Shutdown checklist complete. KEDA is still active. Avoid requests to on-demand apps."
      ;;
    up)
      # Reverse the application order as well, including cnpg-default first.
      INVENTORY="$(awk '{row[NR]=$0} END {for(i=NR;i>0;i--) print row[i]}' <<<"$INVENTORY")"
      for number in 7 6 5 4 3 2 1 0; do
        run_phase "$number"
      done
      check_policies all
      log "Restore checklist complete"
      ;;
  esac
}

main "$@"

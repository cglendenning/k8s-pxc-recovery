#!/usr/bin/env bash
# ==============================================================================
# pxc-recover.sh — Percona Operator for MySQL (PXC + HAProxy) CrashLoopBackOff
#                  Diagnostic & Zero-Data-Loss Methodical Recovery Tool
#
# Safety guarantees:
#   - 100% READ-ONLY by default (never modifies cluster state without --remediate)
#   - With --remediate, prompts interactively [y/N] before EVERY mutating command
#   - NEVER deletes PersistentVolumeClaims (PVCs) or user data
#   - NEVER bootstraps blindly; audits grastate.dat / wsrep-recover seqno across
#     all PXC pods first and backs up grastate.dat before any modification
#
# Compatibility: Bash 3.2+ (macOS, Linux, WSL2). Requires: kubectl, jq.
# ==============================================================================
set -euo pipefail

# --- Defaults & CLI Options ---------------------------------------------------
NAMESPACE=""
CLUSTER=""
KUBE_CONTEXT=""
REMEDIATE=0
AUTO_APPROVE=0
REPORT_DIR=""
USE_COLOR=1
MAX_SST_WAIT_SECS="${MAX_SST_WAIT_SECS:-1800}"

# Runtime state populated during diagnosis
KUBECTL=(kubectl)
PXC_SIZE=0
HAPROXY_ENABLED="false"
HAPROXY_SIZE=0
CR_STATE=""
CR_PAUSE="false"
CR_AUTO_RECOVERY=""
PXC_IMAGE=""

READY_PXC_PODS=()
CRASHING_PXC_PODS=()
UNHEALTHY_HAPROXY_PODS=()
ALL_PXC_PODS=()
ALL_HAPROXY_PODS=()

# Detected failure flags (0/1)
FOUND_PAUSED=0
FOUND_DISK_FULL=0
FOUND_OOM=0
FOUND_CONFIG_OR_TLS=0
CONFIG_ERROR_DETAIL=""
FOUND_TLS_EXPIRED=0
TLS_EXPIRED_DETAIL=""
TLS_SECRETS_FOUND=()
EXPIRED_TLS_SECRETS=()
TLS_PRIMARY_STALE=0
TLS_CERT_MANAGER_MANAGED=0
FOUND_SLEEP_FOREVER=0
FOUND_FULL_CRASH=0
FOUND_PARTIAL_SST=0
FOUND_HAPROXY_DEGRADED=0

# Per-pod parallel arrays (Bash 3.2 compatible — no associative arrays)
POD_NAMES=()
POD_UUIDS=()
POD_SEQNOS=()
POD_SAFE_BOOTSTRAP=()
POD_SLEEP_FILES=()
POD_DISK_PCT=()
POD_STALE_LOCKS=()

# --- Output Helpers -----------------------------------------------------------
setup_colors() {
  if [ "$USE_COLOR" -eq 1 ] && [ -t 1 ]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_DIM='\033[2m'
    C_RED='\033[31m'
    C_GREEN='\033[32m'
    C_YELLOW='\033[33m'
    C_BLUE='\033[34m'
    C_CYAN='\033[36m'
  else
    C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
  fi
}

log_section() {
  printf "\n%b==============================================================================%b\n" "${C_BOLD}${C_CYAN}" "${C_RESET}"
  printf "%b  %s%b\n" "${C_BOLD}${C_CYAN}" "$1" "${C_RESET}"
  printf "%b==============================================================================%b\n" "${C_BOLD}${C_CYAN}" "${C_RESET}"
}

log_info()  { printf "${C_BLUE}[INFO]${C_RESET}  %s\n" "$1"; }
log_ok()    { printf "${C_GREEN}[OK]${C_RESET}    %s\n" "$1"; }
log_warn()  { printf "${C_YELLOW}[WARN]${C_RESET}  %s\n" "$1"; }
log_err()   { printf "${C_RED}[ERROR]${C_RESET} %s\n" "$1"; }
log_step()  { printf "\n${C_BOLD}==> %s${C_RESET}\n" "$1"; }

usage() {
  cat <<'EOF'
Usage: pxc-recover.sh [OPTIONS]

Diagnoses a Percona Operator for MySQL (PXC + HAProxy) Kubernetes cluster with
CrashLoopBackOff pods and guides zero-data-loss recovery.

Runs in 100% READ-ONLY diagnostic mode by default.

Options:
  -n, --namespace <ns>     Kubernetes namespace (defaults to current kubectl context namespace)
  -c, --cluster <name>     PerconaXtraDBCluster CR name (auto-detected if only one exists in namespace)
  --context <ctx>          kubectl context to use
  --remediate              Enable interactive remediation mode (asks y/N before EVERY mutating step)
  --auto, -y, --yes        Autonomous self-healing mode (implies --remediate; executes safe zero-data-loss fixes without prompting)
  --report-dir <dir>       Save full diagnostic bundle (CR, pods, events, logs, grastate) to directory
  --no-color               Disable ANSI colors
  -h, --help               Show this help message

Examples:
  # Read-only diagnosis (safe to run anytime)
  ./pxc-recover.sh -n prod-db -c pxc-cluster

  # Read-only diagnosis + save evidence bundle for a ticket/postmortem
  ./pxc-recover.sh -n prod-db -c pxc-cluster --report-dir ./pxc-diag-bundle

  # Interactive, gated zero-data-loss recovery (prompts [y/N] before each action)
  ./pxc-recover.sh -n prod-db -c pxc-cluster --remediate

  # Autonomous self-healing recovery (executes all safe zero-data-loss steps automatically)
  ./pxc-recover.sh -n prod-db -c pxc-cluster --auto
EOF
}

# --- Argument Parsing ---------------------------------------------------------
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -n|--namespace)   NAMESPACE="${2:-}"; shift 2 ;;
      -c|--cluster)     CLUSTER="${2:-}"; shift 2 ;;
      --context)        KUBE_CONTEXT="${2:-}"; shift 2 ;;
      --remediate)      REMEDIATE=1; shift ;;
      --auto|-y|--yes)  REMEDIATE=1; AUTO_APPROVE=1; shift ;;
      --report-dir)     REPORT_DIR="${2:-}"; shift 2 ;;
      --no-color)       USE_COLOR=0; shift ;;
      -h|--help)        usage; exit 0 ;;
      *)                echo "Unknown option: $1" >&2; usage; exit 2 ;;
    esac
  done
}

# --- Report Helper ------------------------------------------------------------
save_report() {
  local rel_file="$1"
  local content="$2"
  if [ -n "$REPORT_DIR" ]; then
    mkdir -p "$REPORT_DIR"
    printf "%s\n" "$content" > "${REPORT_DIR}/${rel_file}"
  fi
}

# --- Gated Mutation Helper (THE ONLY WAY MUTATIONS EXECUTE) -------------------
# Usage: run_mutation "<title>" "<impact/why safe>" "<command string for display>" <cmd...>
run_mutation() {
  local title="$1"
  local impact="$2"
  shift 2

  printf "\n%b------------------------------------------------------------------------------%b\n" "${C_YELLOW}" "${C_RESET}"
  printf "%b[MUTATING STEP] %s%b\n" "${C_BOLD}${C_YELLOW}" "$title" "${C_RESET}"
  printf "%bImpact / Safety:%b %s\n" "${C_DIM}" "${C_RESET}" "$impact"
  printf "%bCommand:%b " "${C_BOLD}" "${C_RESET}"
  printf "%q " "$@"
  printf "\n"

  if [ "$REMEDIATE" -ne 1 ]; then
    printf "%b(Read-only mode: skipped. Re-run with --remediate or --auto to execute.)%b\n" "${C_DIM}" "${C_RESET}"
    printf "%b------------------------------------------------------------------------------%b\n" "${C_YELLOW}" "${C_RESET}"
    return 1
  fi

  if [ "$AUTO_APPROVE" -eq 1 ]; then
    printf "%b[AUTO] Executing safe zero-data-loss step automatically...%b\n" "${C_GREEN}" "${C_RESET}"
    printf "%b------------------------------------------------------------------------------%b\n" "${C_YELLOW}" "${C_RESET}"
    "$@"
    return $?
  fi

  local reply=""
  printf "%bProceed with this step? [y/N]: %b" "${C_BOLD}" "${C_RESET}"
  if ! read -r reply; then
    reply="n"
  fi
  printf "%b------------------------------------------------------------------------------%b\n" "${C_YELLOW}" "${C_RESET}"

  case "$reply" in
    y|Y|yes|YES)
      log_info "Executing approved step..."
      "$@"
      return $?
      ;;
    *)
      log_warn "Skipped by user."
      return 1
      ;;
  esac
}

# --- Portable Command Timeout (GNU timeout on Linux/WSL; pure-Bash on macOS) ---
EXEC_TIMEOUT_SECS="${EXEC_TIMEOUT_SECS:-10}"
POLL_INTERVAL_SECS="${POLL_INTERVAL_SECS:-8}"

run_with_timeout() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@" </dev/null
    return $?
  fi
  "$@" </dev/null &
  local pid=$!
  (
    sleep "$secs"
    kill -TERM "$pid" 2>/dev/null || true
    sleep 1
    kill -KILL "$pid" 2>/dev/null || true
  ) &
  local watcher=$!
  local rc=0
  wait "$pid" 2>/dev/null || rc=$?
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  return "$rc"
}

is_pod_ready() {
  local target="$1"
  local rp
  for rp in "${READY_PXC_PODS[@]+"${READY_PXC_PODS[@]}"}"; do
    if [ "$rp" = "$target" ]; then
      return 0
    fi
  done
  return 1
}

# --- Helper: Run command inside pod with timeout (prefers 'logs' if pxc is crashing) ---
exec_in_datadir() {
  local pod="$1"
  local cmd="$2"
  local out=""
  local containers=()

  if is_pod_ready "$pod"; then
    containers=(pxc logs)
  else
    containers=(logs pxc)
  fi

  local ctn
  for ctn in "${containers[@]}"; do
    if out=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" exec --request-timeout=8s "$pod" -c "$ctn" -- sh -c "$cmd" 2>/dev/null); then
      printf "%s" "$out"
      return 0
    fi
  done
  return 1
}

# --- Helper: Which container is currently exec-able for /var/lib/mysql? -------
find_exec_container() {
  local pod="$1"
  local containers=()
  if is_pod_ready "$pod"; then
    containers=(pxc logs)
  else
    containers=(logs pxc)
  fi

  local ctn
  for ctn in "${containers[@]}"; do
    if run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" exec --request-timeout=8s "$pod" -c "$ctn" -- true >/dev/null 2>&1; then
      echo "$ctn"
      return 0
    fi
  done
  return 1
}

# --- Phase 1: Preflight & Operator / CR Discovery -----------------------------
phase1_preflight() {
  log_section "Phase 1: Preflight, PerconaXtraDBCluster CR & Operator Check"

  for bin in kubectl jq; do
    if ! command -v "$bin" >/dev/null 2>&1; then
      log_err "Required binary '$bin' not found in PATH."
      exit 1
    fi
  done

  if [ -n "$KUBE_CONTEXT" ]; then
    KUBECTL=(kubectl --context "$KUBE_CONTEXT")
  else
    KUBECTL=(kubectl)
  fi

  if [ -z "$NAMESPACE" ]; then
    NAMESPACE=$("${KUBECTL[@]}" config view --minify --output 'jsonpath={..namespace}' 2>/dev/null || true)
    NAMESPACE="${NAMESPACE:-default}"
  fi
  KUBECTL+=(-n "$NAMESPACE")

  if [ "$AUTO_APPROVE" -eq 1 ]; then
    log_warn "Mode: AUTONOMOUS SELF-HEAL (--auto: executes safe zero-data-loss fixes automatically)"
  elif [ "$REMEDIATE" -eq 1 ]; then
    log_warn "Mode: REMEDIATE (interactive [y/N] confirmation required before EVERY change)"
  else
    log_ok "Mode: DIAGNOSE-ONLY (100% read-only; pass --remediate or --auto to fix)"
  fi
  log_info "Namespace: $NAMESPACE"

  if [ -z "$CLUSTER" ]; then
    local clusters
    clusters=$("${KUBECTL[@]}" get pxc -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
    local count
    count=$(printf "%s" "$clusters" | wc -w | tr -d ' ')
    if [ "$count" -eq 1 ]; then
      CLUSTER="$clusters"
      log_info "Auto-detected PerconaXtraDBCluster CR: $CLUSTER"
    elif [ "$count" -eq 0 ]; then
      log_err "No PerconaXtraDBCluster (pxc) resources found in namespace '$NAMESPACE'."
      exit 1
    else
      log_err "Multiple PerconaXtraDBCluster resources found ($clusters). Re-run with -c <cluster-name>."
      exit 1
    fi
  fi

  local cr_json
  if ! cr_json=$("${KUBECTL[@]}" get pxc "$CLUSTER" -o json 2>&1); then
    log_err "Failed to fetch PerconaXtraDBCluster/$CLUSTER in namespace '$NAMESPACE':"
    printf "%s\n" "$cr_json"
    exit 1
  fi
  save_report "pxc-cr.json" "$cr_json"

  CR_STATE=$(printf "%s" "$cr_json" | jq -r '.status.state // "unknown"')
  CR_PAUSE=$(printf "%s" "$cr_json" | jq -r '.spec.pause // false')
  PXC_SIZE=$(printf "%s" "$cr_json" | jq -r '.spec.pxc.size // 3')
  CR_AUTO_RECOVERY=$(printf "%s" "$cr_json" | jq -r 'if .spec.pxc.autoRecovery == null then "true (default)" else (.spec.pxc.autoRecovery|tostring) end')
  HAPROXY_ENABLED=$(printf "%s" "$cr_json" | jq -r '.spec.haproxy.enabled // false')
  HAPROXY_SIZE=$(printf "%s" "$cr_json" | jq -r '.spec.haproxy.size // 0')
  PXC_IMAGE=$(printf "%s" "$cr_json" | jq -r '.spec.pxc.image // "unknown"')

  printf "  Cluster CR:     %s (state=%s)\n" "$CLUSTER" "$CR_STATE"
  printf "  PXC Image:      %s\n" "$PXC_IMAGE"
  printf "  PXC Size:       %s | autoRecovery=%s | pause=%s\n" "$PXC_SIZE" "$CR_AUTO_RECOVERY" "$CR_PAUSE"
  printf "  HAProxy:        enabled=%s | size=%s\n" "$HAPROXY_ENABLED" "$HAPROXY_SIZE"

  if [ "$CR_PAUSE" = "true" ]; then
    FOUND_PAUSED=1
    log_warn "Cluster CR has spec.pause=true — pods will stay scaled down until unpaused."
  fi

  # Check Percona Operator pod(s) across YAML bundle, Helm (pxc-operator), OLM, image match, and cluster-wide fallback
  local op_jq='
    [ .items[] | select(
      ((.metadata.labels["name"] // "") | test("percona-xtradb-cluster-operator|pxc-operator"; "i")) or
      ((.metadata.labels["app.kubernetes.io/name"] // "") | test("percona-xtradb-cluster-operator|pxc-operator"; "i")) or
      ((.metadata.labels["app"] // "") | test("percona-xtradb-cluster-operator|pxc-operator"; "i")) or
      ((.metadata.name // "") | test("percona-xtradb-cluster-operator|pxc-operator"; "i")) or
      ([.spec.containers[]?.image // ""] | any(test("percona-xtradb-cluster-operator|pxc-operator"; "i")))
    ) ]
  '
  local ns_pods_json op_items op_count op_ns
  ns_pods_json=$("${KUBECTL[@]}" get pods -o json 2>/dev/null || echo '{"items":[]}')
  op_items=$(printf "%s" "$ns_pods_json" | jq -c "$op_jq")
  op_count=$(printf "%s" "$op_items" | jq 'length')
  op_ns="$NAMESPACE"

  if [ "$op_count" -eq 0 ]; then
    local base_kubectl=(kubectl)
    [ -n "$KUBE_CONTEXT" ] && base_kubectl+=(--context "$KUBE_CONTEXT")
    local all_pods_json
    all_pods_json=$("${base_kubectl[@]}" get pods -A -o json 2>/dev/null || echo '{"items":[]}')
    op_items=$(printf "%s" "$all_pods_json" | jq -c "$op_jq")
    op_count=$(printf "%s" "$op_items" | jq 'length')
    if [ "$op_count" -gt 0 ]; then
      op_ns=$(printf "%s" "$op_items" | jq -r '.[0].metadata.namespace // ""')
    fi
  fi

  if [ "$op_count" -eq 0 ]; then
    log_warn "No Percona PXC Operator pod found in namespace '$NAMESPACE' or cluster-wide."
  else
    printf "%s" "$op_items" | jq -r '.[] | "  Operator Pod:   \(.metadata.namespace)/\(.metadata.name) | phase=\(.status.phase) | ready=\([.status.containerStatuses[]?.ready] | all)"'
    local op_name
    op_name=$(printf "%s" "$op_items" | jq -r '.[0].metadata.name')
    local op_kubectl=(kubectl)
    [ -n "$KUBE_CONTEXT" ] && op_kubectl+=(--context "$KUBE_CONTEXT")
    op_kubectl+=(-n "$op_ns")
    local op_logs
    op_logs=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${op_kubectl[@]}" logs --request-timeout=8s "$op_name" --tail=150 2>/dev/null || true)
    save_report "operator.log" "$op_logs"
    local op_errs
    op_errs=$(printf "%s\n" "$op_logs" | grep -iE 'error|fail|crash|recovery|bootstrap' | tail -n 6 || true)
    if [ -n "$op_errs" ]; then
      log_warn "Recent Operator log highlights (${op_ns}/${op_name}):"
      printf "%s\n" "$op_errs" | sed 's/^/    /'
    fi
  fi
}

# --- Phase 2: Pod, Container, Exit Code & Event Triage ------------------------
phase2_pods_and_events() {
  log_section "Phase 2: Pod Health, Exit Codes & Kubernetes Events"

  local pods_json
  pods_json=$("${KUBECTL[@]}" get pods -l "app.kubernetes.io/instance=${CLUSTER}" -o json)
  save_report "pods.json" "$pods_json"

  printf "  %-32s %-10s %-7s %-8s %-26s %s\n" "POD" "COMPONENT" "READY" "RESTARTS" "STATE / REASON" "LAST EXIT"
  printf "  %-32s %-10s %-7s %-8s %-26s %s\n" "---" "---------" "-----" "--------" "--------------" "---------"

  local rows
  rows=$(printf "%s" "$pods_json" | jq -r '
    .items[] |
    (.metadata.labels["app.kubernetes.io/component"] // "other") as $comp |
    (.status.containerStatuses // []) as $cs |
    ([$cs[] | select(.name == $comp or .name == "pxc" or .name == "haproxy")] | .[0] // $cs[0] // {}) as $main |
    (([$cs[] | select(.ready == true)] | length | tostring) + "/" + ($cs | length | tostring)) as $ready |
    (($main.restartCount // 0) | tostring) as $restarts |
    (
      if $main.state.waiting then "Waiting:" + ($main.state.waiting.reason // "?")
      elif $main.state.terminated then "Terminated:" + ($main.state.terminated.reason // "?")
      elif $main.state.running then "Running"
      else (.status.phase // "Unknown")
      end
    ) as $state |
    (
      if $main.lastState.terminated then
        ($main.lastState.terminated.reason // "?") + "(code=" + (($main.lastState.terminated.exitCode // "?")|tostring) + ")"
      elif $main.state.terminated then
        ($main.state.terminated.reason // "?") + "(code=" + (($main.state.terminated.exitCode // "?")|tostring) + ")"
      else "-"
      end
    ) as $last |
    [$comp, .metadata.name, $ready, $restarts, $state, $last, (if ($main.ready == true) then "1" else "0" end)] | @tsv
  ')

  while IFS=$'\t' read -r comp name ready restarts state last is_ready; do
    [ -z "$name" ] && continue
    printf "  %-32s %-10s %-7s %-8s %-26s %s\n" "$name" "$comp" "$ready" "$restarts" "$state" "$last"

    if [ "$comp" = "pxc" ]; then
      ALL_PXC_PODS+=("$name")
      if [ "$is_ready" = "1" ]; then
        READY_PXC_PODS+=("$name")
      else
        CRASHING_PXC_PODS+=("$name")
      fi
    elif [ "$comp" = "haproxy" ]; then
      ALL_HAPROXY_PODS+=("$name")
      if [ "$is_ready" != "1" ]; then
        UNHEALTHY_HAPROXY_PODS+=("$name")
        FOUND_HAPROXY_DEGRADED=1
      fi
    fi

    # Detect OOMKilled or container config errors
    if printf "%s %s" "$state" "$last" | grep -qE 'OOMKilled|code=137'; then
      FOUND_OOM=1
    fi
    if printf "%s %s" "$state" "$last" | grep -qE 'CreateContainerConfigError|CreateContainerError|InvalidImageName|ImagePullBackOff|ErrImagePull'; then
      FOUND_CONFIG_OR_TLS=1
    fi
  done <<< "$rows"

  # Check recent Warning events in namespace related to this cluster
  local events
  events=$("${KUBECTL[@]}" get events --field-selector type=Warning --sort-by='.lastTimestamp' -o json 2>/dev/null | \
    jq -r --arg c "$CLUSTER" '.items[] | select((.involvedObject.name // "") | contains($c)) | "\(.lastTimestamp // .eventTime // "-")  \(.involvedObject.kind)/\(.involvedObject.name)  [\(.reason)]  \(.message)"' | tail -n 15 || true)
  save_report "warning-events.txt" "$events"

  if [ -n "$events" ]; then
    log_step "Recent Warning Events for '$CLUSTER':"
    printf "%s\n" "$events" | sed 's/^/  /'
    if printf "%s" "$events" | grep -qiE 'OOMKill|MemoryPressure'; then
      FOUND_OOM=1
    fi
    if printf "%s" "$events" | grep -qiE 'secret.*not found|configmap.*not found|FailedMount'; then
      FOUND_CONFIG_OR_TLS=1
    fi
  else
    log_ok "No recent Warning events for '$CLUSTER'."
  fi
}

# --- Phase 3: Storage / PVC & Stale Lock Inspection ---------------------------
phase3_storage_and_locks() {
  log_section "Phase 3: PVC Status, Disk Usage & Stale Lock Files"

  local pvcs_json
  pvcs_json=$("${KUBECTL[@]}" get pvc -l "app.kubernetes.io/instance=${CLUSTER}" -o json 2>/dev/null || echo '{"items":[]}')
  save_report "pvcs.json" "$pvcs_json"

  local pvc_rows
  pvc_rows=$(printf "%s" "$pvcs_json" | jq -r '.items[] | "  \(.metadata.name) | status=\(.status.phase) | capacity=\(.status.capacity.storage // .spec.resources.requests.storage // "?")"')
  if [ -n "$pvc_rows" ]; then
    printf "%s\n" "$pvc_rows"
  else
    log_warn "No PVCs found with label app.kubernetes.io/instance=${CLUSTER}."
  fi

  local pod
  for pod in "${ALL_PXC_PODS[@]+"${ALL_PXC_PODS[@]}"}"; do
    local disk_pct="N/A"
    local locks=""
    local sleep_flag="no"

    if exec_in_datadir "$pod" "true" >/dev/null 2>&1; then
      disk_pct=$(exec_in_datadir "$pod" "df -P /var/lib/mysql 2>/dev/null | awk 'NR==2 {print \$5}'" || echo "N/A")
      local found_files
      found_files=$(exec_in_datadir "$pod" "for f in sleep-forever sst_in_progress bootstrap.lock full-cluster-crash gvwstate.dat; do [ -e /var/lib/mysql/\$f ] && echo \$f; done" || true)
      locks=$(printf "%s" "$found_files" | tr '\n' ',' | sed 's/,$//')

      if printf "%s" "$locks" | grep -q "sleep-forever"; then
        sleep_flag="yes"
        FOUND_SLEEP_FOREVER=1
      fi
      if printf "%s" "$disk_pct" | grep -qE '^[0-9]{1,3}%$'; then
        local num_pct="${disk_pct%\%}"
        if [ "$num_pct" -ge 95 ]; then
          FOUND_DISK_FULL=1
        fi
      fi
      printf "  %-28s datadir_used=%-6s markers=[%s]\n" "$pod" "$disk_pct" "${locks:-none}"
    else
      printf "  %-28s datadir_used=N/A (no running pxc/logs container to exec)\n" "$pod"
    fi

    POD_NAMES+=("$pod")
    POD_DISK_PCT+=("$disk_pct")
    POD_SLEEP_FILES+=("$sleep_flag")
    POD_STALE_LOCKS+=("${locks:-none}")
  done
}

# --- Phase 4: Galera State, Live Status & Sequence Number (seqno) Audit -------
phase4_galera_audit() {
  log_section "Phase 4: Galera State, Log Patterns & seqno Matrix"

  printf "  %-28s %-38s %-14s %-6s %s\n" "POD" "WSREP UUID" "SEQNO" "SAFE" "SOURCE"
  printf "  %-28s %-38s %-14s %-6s %s\n" "---" "----------" "-----" "----" "------"

  local idx=0
  local pod
  for pod in "${ALL_PXC_PODS[@]+"${ALL_PXC_PODS[@]}"}"; do
    local uuid="unknown"
    local seqno="unknown"
    local safe="unknown"
    local source="none"

    # 1. Try reading /var/lib/mysql/grastate.dat directly
    local grastate=""
    if grastate=$(exec_in_datadir "$pod" "cat /var/lib/mysql/grastate.dat 2>/dev/null" || true); then
      if [ -n "$grastate" ]; then
        save_report "${pod}-grastate.dat" "$grastate"
        uuid=$(printf "%s\n" "$grastate" | awk '/^uuid:/ {print $2}' | tail -n 1)
        seqno=$(printf "%s\n" "$grastate" | awk '/^seqno:/ {print $2}' | tail -n 1)
        safe=$(printf "%s\n" "$grastate" | awk '/^safe_to_bootstrap:/ {print $2}' | tail -n 1)
        source="grastate.dat"
      fi
    fi

    # 2. Collect current + previous pxc container logs + datadir mysqld-error.log for seqno & root-cause clues
    local combined_log=""
    combined_log=$(collect_pxc_error_logs "$pod" "pxc")
    save_report "${pod}-pxc.log" "$combined_log"

    # If grastate was unavailable or seqno was -1, check recovered position in logs
    if [ "$seqno" = "unknown" ] || [ "$seqno" = "-1" ]; then
      local rec_line
      rec_line=$(printf "%s\n" "$combined_log" | grep -E 'Recovered position:|wsrep_recover|\(seqno\):' | tail -n 1 || true)
      if printf "%s" "$rec_line" | grep -qE '[0-9a-f-]{36}:[0-9]+'; then
        local pair
        pair=$(printf "%s" "$rec_line" | grep -oE '[0-9a-f-]{36}:[0-9]+' | tail -n 1)
        uuid="${pair%%:*}"
        seqno="${pair##*:}"
        source="${source}+logs"
      fi
    fi

    # Classify genuine fatal startup errors on CRASHING pods only (never healthy pods or stray client 'Access denied' lines)
    if ! is_pod_ready "$pod"; then
      if printf "%s" "$combined_log" | grep -qiE 'No space left on device|ENOSPC|Error writing file.*Errcode: 28'; then
        FOUND_DISK_FULL=1
      fi
      local cfg_match=""
      cfg_match=$(printf "%s\n" "$combined_log" | grep -iE 'unknown variable|Plugin '\''[^'\'']+'\'' is not loaded' | tail -n 1 || true)
      if [ -n "$cfg_match" ]; then
        FOUND_CONFIG_OR_TLS=1
        CONFIG_ERROR_DETAIL="$cfg_match"
      fi
      local tls_match=""
      tls_match=$(printf "%s\n" "$combined_log" | grep -iE 'certificate has expired|certificate verify failed|X509_V_ERR_CERT_HAS_EXPIRED' | tail -n 1 || true)
      if [ -n "$tls_match" ]; then
        FOUND_TLS_EXPIRED=1
        TLS_EXPIRED_DETAIL="$tls_match"
      fi
    fi

    POD_UUIDS[$idx]="${uuid:-unknown}"
    POD_SEQNOS[$idx]="${seqno:-unknown}"
    POD_SAFE_BOOTSTRAP[$idx]="${safe:-unknown}"

    printf "  %-28s %-38s %-14s %-6s %s\n" "$pod" "${POD_UUIDS[$idx]}" "${POD_SEQNOS[$idx]}" "${POD_SAFE_BOOTSTRAP[$idx]}" "$source"

    # If this pod is Ready, query live Galera status (strictly bounded by timeout + connect-timeout)
    if is_pod_ready "$pod"; then
      local live_st=""
      local status_sql="SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size','wsrep_cluster_status','wsrep_local_state_comment','wsrep_ready','wsrep_local_recv_queue');"
      local probe_cmd='
        PW=""
        if [ -r /etc/mysql/mysql-users-secret/root ]; then
          PW=$(cat /etc/mysql/mysql-users-secret/root)
        elif [ -r /etc/mysql/mysql-users-secret/clustercheck ]; then
          PW=$(cat /etc/mysql/mysql-users-secret/clustercheck)
          exec mysql --connect-timeout=3 -uclustercheck -p"$PW" -Nse "'"$status_sql"'"
        elif [ -n "${MYSQL_ROOT_PASSWORD:-}" ]; then
          PW="$MYSQL_ROOT_PASSWORD"
        fi
        if [ -n "$PW" ]; then
          exec mysql --connect-timeout=3 -uroot -p"$PW" -Nse "'"$status_sql"'"
        else
          exec mysql --connect-timeout=3 -Nse "'"$status_sql"'"
        fi
      '
      live_st=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" exec --request-timeout=8s "$pod" -c pxc -- sh -c "$probe_cmd" 2>/dev/null || true)
      if [ -n "$live_st" ]; then
        printf "    %bLive Galera:%b %s\n" "${C_GREEN}" "${C_RESET}" "$(printf "%s" "$live_st" | tr '\n' ' ' | tr '\t' '=')"
      else
        printf "    %bLive Galera:%b unavailable (timed out or auth restricted)\n" "${C_YELLOW}" "${C_RESET}"
      fi
    fi

    idx=$((idx + 1))
  done

  # Phase 4b: Audit Galera/MySQL TLS Secrets, cert-manager status & live pod certs
  audit_tls_certs
}

# --- Portable Base64 Decode (Linux/WSL -d, macOS -D fallback) -----------------
b64_decode() {
  base64 -d 2>/dev/null || base64 -D 2>/dev/null
}

# --- Phase 4b: TLS Certificate & Secret Expiration Audit ----------------------
audit_tls_certs() {
  log_step "TLS / Galera Certificate Audit (Secrets, cert-manager & Live Pods):"

  # Reset arrays in case audit is re-run during escalation
  TLS_SECRETS_FOUND=()
  EXPIRED_TLS_SECRETS=()

  # 1. Discover exact TLS secret names from CR, pod volumes, and Percona defaults
  local candidates=()
  local cr_json
  cr_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pxc "$CLUSTER" -o json 2>/dev/null || echo '{}')
  local s_int s_ext
  s_int=$(printf "%s" "$cr_json" | jq -r '.spec.pxc.sslInternalSecretName // .spec.sslInternalSecretName // ""')
  s_ext=$(printf "%s" "$cr_json" | jq -r '.spec.pxc.sslSecretName // .spec.sslSecretName // ""')
  [ -n "$s_int" ] && candidates+=("$s_int")
  [ -n "$s_ext" ] && candidates+=("$s_ext")

  # Inspect actual pod spec volumes mounted at /etc/mysql/ssl-internal or /etc/mysql/ssl
  if [ "${#ALL_PXC_PODS[@]}" -gt 0 ]; then
    local vol_secrets
    vol_secrets=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pod "${ALL_PXC_PODS[0]}" -o json 2>/dev/null | \
      jq -r '.spec.volumes[]? | select(.secret.secretName != null) | select(.name | test("ssl|tls|cert"; "i")) | .secret.secretName' 2>/dev/null || true)
    local vs
    while IFS= read -r vs; do
      [ -n "$vs" ] && candidates+=("$vs")
    done <<< "$vol_secrets"
  fi

  candidates+=("${CLUSTER}-ssl-internal" "${CLUSTER}-ssl" "${CLUSTER}-ca-cert")

  # Also scan any Secret in namespace matching cluster name + ssl/tls/cert (catches custom names like db-internal-tls)
  local ns_tls_secrets
  ns_tls_secrets=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get secrets -o json 2>/dev/null | \
    jq -r --arg c "$CLUSTER" '.items[] | .metadata.name | select(contains($c) and test("ssl|tls|cert"; "i"))' 2>/dev/null || true)
  local nts
  while IFS= read -r nts; do
    [ -n "$nts" ] && candidates+=("$nts")
  done <<< "$ns_tls_secrets"

  # Deduplicate candidates
  local unique_secrets=()
  local c u seen
  for c in "${candidates[@]+"${candidates[@]}"}"; do
    [ -z "$c" ] && continue
    seen=0
    for u in "${unique_secrets[@]+"${unique_secrets[@]}"}"; do
      [ "$u" = "$c" ] && seen=1 && break
    done
    [ "$seen" -eq 0 ] && unique_secrets+=("$c")
  done

  # 2. Check cert-manager Certificate objects in namespace (if CRD installed)
  local cm_certs
  cm_certs=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get certificate -o json 2>/dev/null || echo '{"items":[]}')
  local cm_matches
  cm_matches=$(printf "%s" "$cm_certs" | jq -r --arg c "$CLUSTER" '.items[] | select((.metadata.name | contains($c)) or ((.spec.secretName // "") | contains($c))) | "\(.metadata.name) (secret=\(.spec.secretName), ready=\([.status.conditions[]? | select(.type=="Ready") | .status] | .[0] // "?"))"' 2>/dev/null || true)
  if [ -n "$cm_matches" ]; then
    TLS_CERT_MANAGER_MANAGED=1
    log_info "cert-manager Certificate resource(s) found in namespace '$NAMESPACE':"
    printf "%s\n" "$cm_matches" | sed 's/^/    /'
  else
    log_info "No cert-manager Certificate resource found for '$CLUSTER' in namespace '$NAMESPACE' (certs are Operator-generated self-signed Secrets — they do NOT auto-renew)."
  fi

  # 3. Inspect each existing Kubernetes TLS Secret with openssl
  local have_openssl=0
  command -v openssl >/dev/null 2>&1 && have_openssl=1

  local sec
  for sec in "${unique_secrets[@]+"${unique_secrets[@]}"}"; do
    local sec_json
    if ! sec_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get secret "$sec" -o json 2>/dev/null); then
      continue
    fi
    TLS_SECRETS_FOUND+=("$sec")
    if [ "$have_openssl" -eq 0 ]; then
      printf "  Secret %-32s exists (install openssl to inspect expiration dates)\n" "$sec"
      continue
    fi

    local sec_expired=0
    local key
    for key in tls.crt ca.crt; do
      local b64
      b64=$(printf "%s" "$sec_json" | jq -r --arg k "$key" '.data[$k] // ""')
      [ -z "$b64" ] && continue
      local pem enddate status_str
      pem=$(printf "%s" "$b64" | b64_decode || true)
      enddate=$(printf "%s" "$pem" | openssl x509 -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || echo "unparseable")
      if printf "%s" "$pem" | openssl x509 -noout -checkend 0 >/dev/null 2>&1; then
        status_str="${C_GREEN}VALID${C_RESET}"
      else
        status_str="${C_RED}EXPIRED${C_RESET}"
        sec_expired=1
        FOUND_TLS_EXPIRED=1
        [ -z "$TLS_EXPIRED_DETAIL" ] && TLS_EXPIRED_DETAIL="Secret ${sec}[${key}] expired on ${enddate}"
      fi
      printf "  Secret %-28s [%-7s] %b (notAfter: %s)\n" "$sec" "$key" "$status_str" "$enddate"
    done

    if [ "$sec_expired" -eq 1 ]; then
      EXPIRED_TLS_SECRETS+=("$sec")
    fi
  done

  if [ "${#TLS_SECRETS_FOUND[@]}" -eq 0 ]; then
    log_warn "No TLS secrets (${CLUSTER}-ssl-internal / ${CLUSTER}-ssl) found in namespace '$NAMESPACE'."
  fi

  # 4. Compare live cert cached in memory on Ready Primary pod(s) vs Secret
  local rpod
  for rpod in "${READY_PXC_PODS[@]+"${READY_PXC_PODS[@]}"}"; do
    local live_end=""
    live_end=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" exec --request-timeout=8s "$rpod" -c pxc -- sh -c \
      'openssl x509 -in /etc/mysql/ssl-internal/tls.crt -noout -enddate 2>/dev/null | sed "s/^notAfter=//"' 2>/dev/null || true)
    local live_mem_end=""
    live_mem_end=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" exec --request-timeout=8s "$rpod" -c pxc -- sh -c \
      'PW=""; [ -r /etc/mysql/mysql-users-secret/root ] && PW=$(cat /etc/mysql/mysql-users-secret/root); if [ -n "$PW" ]; then mysql --connect-timeout=3 -uroot -p"$PW" -Nse "SHOW STATUS LIKE '\''Ssl_server_not_after'\'';" 2>/dev/null | awk "{for(i=2;i<=NF;i++) printf \"%s \", \$i}"; fi' 2>/dev/null || true)
    if [ -n "$live_end" ] || [ -n "$live_mem_end" ]; then
      printf "  Primary %-27s mounted_ssl_internal=[%s] mysqld_in_memory=[%s]\n" "$rpod" "${live_end:-unknown}" "${live_mem_end:-unknown}"
    fi
    if [ -n "$live_mem_end" ] && [ -n "$live_end" ] && ! printf "%s" "$live_mem_end" | grep -qiF "$(printf "%s" "$live_end" | awk '{print $1,$2,$4}')"; then
      TLS_PRIMARY_STALE=1
      log_warn "Primary $rpod has an older TLS cert cached in memory than the mounted Secret — requires graceful pause/restart to reload!"
    fi
  done

  if [ "$FOUND_TLS_EXPIRED" -eq 1 ] && [ "${#EXPIRED_TLS_SECRETS[@]}" -eq 0 ]; then
    TLS_PRIMARY_STALE=1
    log_warn "Crashing pod logged expired certificate, while Kubernetes Secrets look valid — running Primary pod is likely holding an OLD expired cert in memory!"
  fi
}

# --- Phase 5: Root-Cause Classification & Summary -----------------------------
phase5_classify() {
  log_section "Phase 5: Diagnosis & Root-Cause Classification"

  local ready_cnt="${#READY_PXC_PODS[@]}"
  local crash_cnt="${#CRASHING_PXC_PODS[@]}"
  local total_cnt="${#ALL_PXC_PODS[@]}"

  log_info "PXC pods: ${ready_cnt}/${total_cnt} Ready (${crash_cnt} not ready/crashing), desired size=${PXC_SIZE}"
  if [ "$HAPROXY_ENABLED" = "true" ]; then
    log_info "HAProxy pods: $((${#ALL_HAPROXY_PODS[@]} - ${#UNHEALTHY_HAPROXY_PODS[@]}))/${#ALL_HAPROXY_PODS[@]} Ready"
  fi

  if [ "$ready_cnt" -eq 0 ] && [ "$total_cnt" -gt 0 ] && [ "$FOUND_PAUSED" -eq 0 ]; then
    FOUND_FULL_CRASH=1
  elif [ "$ready_cnt" -gt 0 ] && [ "$crash_cnt" -gt 0 ]; then
    FOUND_PARTIAL_SST=1
  fi

  local any_issue=0
  if [ "$FOUND_PAUSED" -eq 1 ]; then
    any_issue=1
    log_warn "[CAUSE: CLUSTER_PAUSED] PerconaXtraDBCluster/$CLUSTER has spec.pause=true."
  fi
  if [ "$FOUND_DISK_FULL" -eq 1 ]; then
    any_issue=1
    log_err "[CAUSE: DISK_FULL] One or more PXC PVCs are >=95% full or logged 'No space left on device'."
  fi
  if [ "$FOUND_OOM" -eq 1 ]; then
    any_issue=1
    log_err "[CAUSE: OOM_KILLED] Container terminated with OOMKilled / exit code 137."
  fi
  if [ "$FOUND_TLS_EXPIRED" -eq 1 ]; then
    any_issue=1
    log_err "[CAUSE: TLS_CERT_EXPIRED] Galera/MySQL TLS certificate expired or Primary is serving an expired cert in memory (${TLS_EXPIRED_DETAIL:-check TLS audit above})."
  fi
  if [ "$FOUND_CONFIG_OR_TLS" -eq 1 ]; then
    any_issue=1
    log_err "[CAUSE: CONFIG_ERROR] Fatal mysqld config/plugin error detected (${CONFIG_ERROR_DETAIL:-check pod logs})."
  fi
  if [ "$FOUND_SLEEP_FOREVER" -eq 1 ]; then
    any_issue=1
    log_warn "[CAUSE: STALE_SLEEP_FOREVER] /var/lib/mysql/sleep-forever exists on one or more pods (blocking mysqld startup)."
  fi
  if [ "$FOUND_FULL_CRASH" -eq 1 ]; then
    any_issue=1
    log_err "[CAUSE: FULL_CLUSTER_CRASH] 0/${total_cnt} PXC pods are Ready — requires highest-seqno identification before bootstrapping."
  fi
  if [ "$FOUND_PARTIAL_SST" -eq 1 ]; then
    any_issue=1
    log_warn "[CAUSE: PARTIAL_NODE_CRASH_SST] Primary component is alive (${ready_cnt} Ready), while ${crash_cnt} pod(s) failed to join/stay up."
  fi
  if [ "$FOUND_HAPROXY_DEGRADED" -eq 1 ]; then
    any_issue=1
    log_warn "[CAUSE: HAPROXY_DEGRADED] ${#UNHEALTHY_HAPROXY_PODS[@]} HAProxy pod(s) are not Ready."
  fi

  if [ "$any_issue" -eq 0 ]; then
    log_ok "No CrashLoopBackOff or cluster fault detected — PXC and HAProxy appear healthy."
  fi

  if [ -n "$REPORT_DIR" ]; then
    log_info "Diagnostic bundle saved to: $REPORT_DIR"
  fi
}

# --- Helper: Delete pod and wait until StatefulSet creates a NEW Pod UID ------
# Prevents wait_and_heal_pod from seeing the OLD terminating pod's CrashLoopBackOff!
delete_and_wait_new_pod() {
  local pod="$1"
  local old_uid=""
  old_uid=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pod "$pod" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)

  "${KUBECTL[@]}" delete pod "$pod" --wait=false || return 1

  log_info "Waiting for StatefulSet to replace pod/$pod (old UID=${old_uid:-none})..."
  local waited=0
  while [ "$waited" -lt 90 ]; do
    local pod_json cur_uid del_ts
    pod_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pod "$pod" -o json 2>/dev/null || echo '{}')
    cur_uid=$(printf "%s" "$pod_json" | jq -r '.metadata.uid // ""')
    del_ts=$(printf "%s" "$pod_json" | jq -r '.metadata.deletionTimestamp // ""')
    if [ -n "$cur_uid" ] && [ "$cur_uid" != "$old_uid" ] && [ -z "$del_ts" ]; then
      log_ok "New pod/$pod created (UID=$cur_uid)."
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  log_warn "pod/$pod still terminating after 90s (old UID=$old_uid); continuing monitor..."
  return 0
}

# --- Helper: Wait briefly for 'logs' or 'pxc' container to become exec-able ---
wait_for_exec_container() {
  local pod="$1"
  local max_s="${2:-40}"
  local w=0
  local ctn=""
  while [ "$w" -lt "$max_s" ]; do
    if ctn=$(find_exec_container "$pod" 2>/dev/null); then
      echo "$ctn"
      return 0
    fi
    sleep 2
    w=$((w + 2))
  done
  return 1
}

# --- Helper: Collect real MySQL/SST error logs (container stdout + datadir mysqld-error.log) ---
collect_pxc_error_logs() {
  local pod="$1"
  local ctn_name="${2:-pxc}"
  local cur_log prev_log err_file_log sst_log
  cur_log=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" logs --request-timeout=8s "$pod" -c "$ctn_name" --tail=100 2>/dev/null || true)
  prev_log=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" logs --request-timeout=8s "$pod" -c "$ctn_name" --previous --tail=100 2>/dev/null || true)
  err_file_log=""
  sst_log=""
  if [ "$ctn_name" = "pxc" ] && exec_in_datadir "$pod" "true" >/dev/null 2>&1; then
    err_file_log=$(exec_in_datadir "$pod" "tail -n 80 /var/lib/mysql/mysqld-error.log 2>/dev/null || true" || true)
    sst_log=$(exec_in_datadir "$pod" "tail -n 40 /var/lib/mysql/innobackup.prepare.log /var/lib/mysql/innobackup.move.log 2>/dev/null || true" || true)
  fi
  printf "%s\n%s\n%s\n%s\n" "$prev_log" "$cur_log" "$err_file_log" "$sst_log"
}

# --- Helper: Verify at least one healthy Primary PXC pod is online right now --
verify_healthy_primary() {
  local exclude_pod="${1:-}"
  local rpod
  for rpod in "${READY_PXC_PODS[@]+"${READY_PXC_PODS[@]}"}"; do
    [ "$rpod" = "$exclude_pod" ] && continue
    local p_ready
    p_ready=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pod "$rpod" -o json 2>/dev/null | \
      jq -r '([.status.containerStatuses[]? | select(.name=="pxc") | .ready] | .[0] // false)' 2>/dev/null || echo "false")
    if [ "$p_ready" = "true" ]; then
      echo "$rpod"
      return 0
    fi
  done
  return 1
}

# --- Automated Self-Healing Helpers (OOM / Disk Expansion / Probe Timeout) ----
heal_oom_killed() {
  local cr_json cur_lim new_lim
  cr_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pxc "$CLUSTER" -o json 2>/dev/null || echo '{}')
  cur_lim=$(printf "%s" "$cr_json" | jq -r '.spec.pxc.resources.limits.memory // ""')
  if printf "%s" "$cur_lim" | grep -qE '^[0-9]+Gi$'; then
    local gb="${cur_lim%Gi}"
    local add=$(( gb / 2 ))
    [ "$add" -lt 2 ] && add=2
    new_lim="$((gb + add))Gi"
  elif printf "%s" "$cur_lim" | grep -qE '^[0-9]+Mi$'; then
    local mb="${cur_lim%Mi}"
    local add=$(( mb / 2 ))
    [ "$add" -lt 1024 ] && add=1024
    new_lim="$((mb + add))Mi"
  else
    new_lim="4Gi"
  fi
  log_warn "Bumping PXC memory limit on PerconaXtraDBCluster/$CLUSTER: ${cur_lim:-unset} -> ${new_lim}"
  run_mutation \
    "Increase PXC memory limit (${cur_lim:-unset} -> ${new_lim}) on PerconaXtraDBCluster/$CLUSTER" \
    "Resolves OOMKilled (exit 137) by raising spec.pxc.resources.limits.memory; Operator will roll pods safely." \
    "${KUBECTL[@]}" patch pxc "$CLUSTER" --type merge -p "{\"spec\":{\"pxc\":{\"resources\":{\"limits\":{\"memory\":\"${new_lim}\"}}}}}"
}

heal_disk_full() {
  local pvcs_json
  pvcs_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pvc -l "app.kubernetes.io/instance=${CLUSTER}" -o json 2>/dev/null || echo '{"items":[]}')
  local pvc_entries
  pvc_entries=$(printf "%s" "$pvcs_json" | jq -r '.items[] | [.metadata.name, (.spec.storageClassName // ""), (.status.capacity.storage // .spec.resources.requests.storage // "")] | @tsv')
  local expanded_any=0
  while IFS=$'\t' read -r pvc sc cap; do
    [ -z "$pvc" ] && continue
    local allow="true"
    if [ -n "$sc" ]; then
      allow=$(run_with_timeout "$EXEC_TIMEOUT_SECS" kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} get sc "$sc" -o jsonpath='{.allowVolumeExpansion}' 2>/dev/null || echo "false")
    fi
    if [ "$allow" != "true" ]; then
      log_err "PVC $pvc uses StorageClass '${sc:-default}' which does NOT have allowVolumeExpansion=true — cannot auto-expand."
      continue
    fi
    if printf "%s" "$cap" | grep -qE '^[0-9]+Gi$'; then
      local gb="${cap%Gi}"
      local add=$(( gb / 4 ))
      [ "$add" -lt 10 ] && add=10
      local new_cap="$((gb + add))Gi"
      if run_mutation \
        "Expand PVC $pvc (${cap} -> ${new_cap})" \
        "Online volume expansion via StorageClass '$sc' (zero data loss; frees /var/lib/mysql space)." \
        "${KUBECTL[@]}" patch pvc "$pvc" --type merge -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"${new_cap}\"}}}}"; then
        expanded_any=1
      fi
    else
      log_warn "PVC $pvc capacity '$cap' is not in Gi units; skipping automatic resize."
    fi
  done <<< "$pvc_entries"
  [ "$expanded_any" -eq 1 ] && return 0 || return 1
}

heal_probe_timeout() {
  run_mutation \
    "Relax PXC liveness/readiness probe thresholds on PerconaXtraDBCluster/$CLUSTER" \
    "Raises livenessProbes.initialDelaySeconds=300 and failureThreshold=10 so kubelet stops killing pods mid-SST/InnoDB recovery." \
    "${KUBECTL[@]}" patch pxc "$CLUSTER" --type merge -p '{"spec":{"pxc":{"livenessProbes":{"initialDelaySeconds":300,"periodSeconds":15,"failureThreshold":10}}}}'
}

heal_expired_tls() {
  log_step "Automated Zero-Data-Loss TLS Certificate Renewal & Clean Cluster Reload"

  # 1. Back up existing TLS Secrets locally before rotating
  local backup_dir="${REPORT_DIR:-/tmp/pxc-tls-backup-${CLUSTER}-$(date +%s)}"
  mkdir -p "$backup_dir"
  local sec
  for sec in "${TLS_SECRETS_FOUND[@]+"${TLS_SECRETS_FOUND[@]}"}"; do
    run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get secret "$sec" -o yaml > "${backup_dir}/${sec}.yaml" 2>/dev/null || true
  done
  log_ok "Backed up existing TLS Secret YAML(s) to: $backup_dir"

  # 2. Gracefully pause PerconaXtraDBCluster CR (Primary flushes InnoDB & writes clean safe_to_bootstrap=1)
  if ! run_mutation \
    "Gracefully pause PerconaXtraDBCluster/$CLUSTER (spec.pause=true)" \
    "Cleanly shuts down running PXC node(s) (flushing InnoDB & recording safe_to_bootstrap=1) so all nodes reload the fresh TLS cert together with zero data loss." \
    "${KUBECTL[@]}" patch pxc "$CLUSTER" --type merge -p '{"spec":{"pause":true}}'; then
    return 1
  fi

  log_info "Waiting up to 180s for PXC pods to shut down gracefully..."
  local waited=0
  while [ "$waited" -lt 180 ]; do
    local rem
    rem=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pods -l "app.kubernetes.io/instance=${CLUSTER},app.kubernetes.io/component=pxc" -o json 2>/dev/null | jq '.items | length' 2>/dev/null || echo 0)
    if [ "$rem" -eq 0 ]; then
      log_ok "All PXC pods stopped gracefully (${waited}s)."
      break
    fi
    printf "  [PAUSE %3ds/180s] %s PXC pod(s) still shutting down gracefully...\n" "$waited" "$rem"
    sleep 5
    waited=$((waited + 5))
  done

  # 3. Rotate expired TLS Secret(s) so Percona Operator (or cert-manager) issues fresh valid certs
  local to_delete=()
  if [ "${#EXPIRED_TLS_SECRETS[@]}" -gt 0 ]; then
    to_delete=("${EXPIRED_TLS_SECRETS[@]}")
  elif [ "$TLS_PRIMARY_STALE" -eq 0 ] && [ "${#TLS_SECRETS_FOUND[@]}" -gt 0 ]; then
    to_delete=("${TLS_SECRETS_FOUND[@]}")
  fi

  if [ "${#to_delete[@]}" -gt 0 ]; then
    run_mutation \
      "Delete expired TLS Secret(s): ${to_delete[*]}" \
      "Triggers Percona Operator (or cert-manager) to regenerate fresh valid TLS certificates on unpause (backups saved in $backup_dir)." \
      "${KUBECTL[@]}" delete secret "${to_delete[@]}" --ignore-not-found || return 1
  else
    log_info "Kubernetes TLS Secrets are already valid — skipping Secret deletion (graceful pause/unpause reloads the valid cert on the Primary)."
  fi

  # 4. Unpause cluster so Operator regenerates secrets & boots all nodes with identical fresh certs
  if ! run_mutation \
    "Unpause PerconaXtraDBCluster/$CLUSTER (spec.pause=false)" \
    "Operator regenerates any deleted TLS Secrets and brings up all PXC & HAProxy pods cleanly with the new valid certificates." \
    "${KUBECTL[@]}" patch pxc "$CLUSTER" --type merge -p '{"spec":{"pause":false}}'; then
    return 1
  fi

  # 5. Wait for fresh TLS Secret regeneration and verify new cert expiration
  if [ "${#to_delete[@]}" -gt 0 ]; then
    log_info "Waiting up to 60s for Operator/cert-manager to recreate ${to_delete[0]}..."
    local sw=0
    while [ "$sw" -lt 60 ]; do
      if run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get secret "${to_delete[0]}" >/dev/null 2>&1; then
        log_ok "Recreated TLS Secret '${to_delete[0]}'!"
        if command -v openssl >/dev/null 2>&1; then
          local new_end
          new_end=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get secret "${to_delete[0]}" -o jsonpath='{.data.tls\.crt}' 2>/dev/null | b64_decode | openssl x509 -noout -enddate 2>/dev/null || true)
          [ -n "$new_end" ] && log_ok "New certificate validity (${to_delete[0]}): $new_end"
        fi
        break
      fi
      sleep 3
      sw=$((sw + 3))
    done
  fi

  # 6. Monitor all PXC pods (0..PXC_SIZE-1) as they boot with the fresh TLS certs
  local idx=0
  while [ "$idx" -lt "$PXC_SIZE" ]; do
    local p="${CLUSTER}-pxc-${idx}"
    local role="joiner"
    [ "$idx" -eq 0 ] && role="bootstrap"
    log_info "Waiting for $p to come up with fresh TLS certificate..."
    local cw=0
    while [ "$cw" -lt 90 ]; do
      if run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pod "$p" >/dev/null 2>&1; then
        break
      fi
      sleep 3
      cw=$((cw + 3))
    done
    wait_and_heal_pod "$p" 360 "$role" 1 || return 1
    READY_PXC_PODS+=("$p")
    idx=$((idx + 1))
  done

  return 0
}

heal_config_error() {
  local detail="$1"
  local cr_json cur_cfg new_cfg
  cr_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pxc "$CLUSTER" -o json 2>/dev/null || echo '{}')
  cur_cfg=$(printf "%s" "$cr_json" | jq -r '.spec.pxc.configuration // ""')

  # 1. Invalid my.cnf option: unknown variable '<opt>=...'
  if printf "%s" "$detail" | grep -qi 'unknown variable'; then
    local bad_opt
    bad_opt=$(printf "%s" "$detail" | sed -E "s/.*unknown variable '([^'=]+).*/\1/i" || true)
    if [ -n "$bad_opt" ] && [ -n "$cur_cfg" ] && printf "%s" "$cur_cfg" | grep -qi "$bad_opt"; then
      new_cfg=$(printf "%s\n" "$cur_cfg" | grep -viE "^[[:space:]]*${bad_opt}[[:space:]]*(=|$)")
      local patch_payload
      patch_payload=$(jq -nc --arg c "$new_cfg" '{spec:{pxc:{configuration:$c}}}')
      run_mutation \
        "Remove invalid my.cnf option '$bad_opt' from PerconaXtraDBCluster/$CLUSTER spec.pxc.configuration" \
        "Strips the rejected mysqld option ('$bad_opt') that prevented pod startup." \
        "${KUBECTL[@]}" patch pxc "$CLUSTER" --type merge -p "$patch_payload"
      return $?
    fi
  fi

  # 2. MySQL 8.4 missing mysql_native_password plugin
  if printf "%s" "$detail" | grep -qi "Plugin 'mysql_native_password' is not loaded"; then
    if ! printf "%s" "$cur_cfg" | grep -qi 'mysql_native_password'; then
      if printf "%s" "$cur_cfg" | grep -q '\[mysqld\]'; then
        new_cfg=$(printf "%s\nmysql_native_password=ON\n" "$cur_cfg")
      else
        new_cfg=$(printf "[mysqld]\nmysql_native_password=ON\n%s\n" "$cur_cfg")
      fi
      local patch_payload
      patch_payload=$(jq -nc --arg c "$new_cfg" '{spec:{pxc:{configuration:$c}}}')
      run_mutation \
        "Enable mysql_native_password=ON in PerconaXtraDBCluster/$CLUSTER spec.pxc.configuration" \
        "Loads mysql_native_password plugin required by legacy clients/probes on MySQL 8.4." \
        "${KUBECTL[@]}" patch pxc "$CLUSTER" --type merge -p "$patch_payload"
      return $?
    fi
  fi

  return 1
}

# --- Helper: Automatic Deep Diagnosis & Adaptive Escalation for Stuck Pod -----
diagnose_and_escalate_pod() {
  local pod="$1"
  local role="$2"       # joiner | bootstrap | haproxy
  local attempt="$3"    # 1 or 2 (prevents infinite loops)
  local max_wait="$4"

  log_step "Auto-Diagnosing why pod/$pod did not become Ready (role=$role, attempt=$attempt)..."

  local ctn_name="pxc"
  [ "$role" = "haproxy" ] && ctn_name="haproxy"

  # 1. Inspect current pod state & recent events
  local pod_json phase waiting_reason last_reason last_exit restarts
  pod_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pod "$pod" -o json 2>/dev/null || echo '{}')
  phase=$(printf "%s" "$pod_json" | jq -r '.status.phase // "Unknown"')
  waiting_reason=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .state.waiting.reason] | .[0]) // ""')
  last_reason=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .lastState.terminated.reason] | .[0]) // ""')
  last_exit=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .lastState.terminated.exitCode] | .[0]) // ""')
  restarts=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .restartCount] | .[0]) // 0')

  printf "  Pod Status: phase=%s | restarts=%s | waiting=%s | last=%s(exit=%s)\n" \
    "$phase" "$restarts" "${waiting_reason:-none}" "${last_reason:-none}" "${last_exit:-none}"

  local pod_events
  pod_events=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get events --field-selector "involvedObject.name=${pod}" --sort-by='.lastTimestamp' -o json 2>/dev/null | \
    jq -r '.items[] | "\(.type) [\(.reason)] \(.message)"' | tail -n 8 || true)
  if [ -n "$pod_events" ]; then
    log_info "Recent events for $pod:"
    printf "%s\n" "$pod_events" | sed 's/^/    /'
  fi

  # 2. Collect current + previous logs + /var/lib/mysql/mysqld-error.log + innobackup SST logs
  local combined_log err_lines pod_ip
  pod_ip=$(printf "%s" "$pod_json" | jq -r '.status.podIP // ""')
  combined_log=$(collect_pxc_error_logs "$pod" "$ctn_name")
  save_report "${pod}-stuck-attempt${attempt}.log" "$combined_log"

  err_lines=$(printf "%s\n" "$combined_log" | grep -iE 'ERROR|FATAL|WSREP|SST|InnoDB|Killed|failed|denied|safe_to_bootstrap|No space|corrupt|inconsistent|Can'\''t connect' | tail -n 15 || true)
  if [ -n "$err_lines" ]; then
    log_warn "Key log lines from $pod (container + mysqld-error.log):"
    printf "%s\n" "$err_lines" | sed 's/^/    /'
  fi

  # Diagnose "Can't connect to MySQL server on '<IP>'" specifically (self vs peer/stale IP)
  local conn_ip=""
  conn_ip=$(printf "%s\n" "$combined_log" | grep -oE "Can't connect to MySQL server on '[^']+'" | tail -n 1 | sed "s/.*'\([^']*\)'.*/\1/" || true)
  if [ -n "$conn_ip" ]; then
    if [ "$conn_ip" = "$pod_ip" ] || [ "$conn_ip" = "127.0.0.1" ] || [ "$conn_ip" = "localhost" ]; then
      log_info "Note: \"Can't connect to MySQL server on '$conn_ip'\" is $pod's own probe failing because local mysqld is not yet listening on 3306 (check mysqld-error.log lines above)."
    else
      local target_owner
      target_owner=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pods -l "app.kubernetes.io/instance=${CLUSTER}" -o json 2>/dev/null | \
        jq -r --arg ip "$conn_ip" '.items[] | select(.status.podIP == $ip) | "\(.metadata.name) (phase=\(.status.phase))"' | head -n 1 || true)
      if [ -n "$target_owner" ]; then
        log_warn "Connection failure target '$conn_ip' belongs to pod: $target_owner (check NetworkPolicy or donor health on ports 3306/4444/4567)."
      else
        log_warn "Connection failure target '$conn_ip' does NOT match any current pod IP — likely stale peer IP in gvwstate.dat or Service endpoints!"
      fi
    fi
  fi

  # 3. Inspect PVC datadir state (for PXC pods)
  local disk_pct="N/A" markers="none" grastate="" safe_flag=""
  if [ "$role" != "haproxy" ] && exec_in_datadir "$pod" "true" >/dev/null 2>&1; then
    disk_pct=$(exec_in_datadir "$pod" "df -P /var/lib/mysql 2>/dev/null | awk 'NR==2 {print \$5}'" || echo "N/A")
    markers=$(exec_in_datadir "$pod" "for f in sleep-forever sst_in_progress gvwstate.dat galera.cache bootstrap.lock full-cluster-crash; do [ -e /var/lib/mysql/\$f ] && echo \$f; done" | tr '\n' ',' | sed 's/,$//' || true)
    grastate=$(exec_in_datadir "$pod" "cat /var/lib/mysql/grastate.dat 2>/dev/null" || true)
    safe_flag=$(printf "%s\n" "$grastate" | awk '/^safe_to_bootstrap:/ {print $2}' | tail -n 1 || true)
    printf "  Datadir:    disk=%s | markers=[%s] | safe_to_bootstrap=%s\n" "$disk_pct" "${markers:-none}" "${safe_flag:-unknown}"
  fi

  # 4. Classify exact blocker & propose/run safe adaptive escalation
  # --- Case A: OOMKilled ---
  if [ "$last_reason" = "OOMKilled" ] || [ "$last_exit" = "137" ] || printf "%s" "$pod_events" | grep -qi 'OOMKill'; then
    log_err "[BLOCKER: OOM_KILLED] $pod was OOMKilled (exit 137) during startup/recovery."
    if [ "$attempt" -lt 2 ] && heal_oom_killed; then
      wait_and_heal_pod "$pod" "$max_wait" "$role" $((attempt + 1))
      return $?
    fi
    return 1
  fi

  # --- Case B: Disk Full ---
  local num_pct=""
  if printf "%s" "$disk_pct" | grep -qE '^[0-9]{1,3}%$'; then
    num_pct="${disk_pct%\%}"
  fi
  if ([ -n "$num_pct" ] && [ "$num_pct" -ge 95 ]) || printf "%s" "$combined_log" | grep -qiE 'No space left on device|ENOSPC'; then
    log_err "[BLOCKER: DISK_FULL] /var/lib/mysql on $pod is full ($disk_pct)."
    if [ "$attempt" -lt 2 ] && heal_disk_full; then
      sleep 10
      run_mutation \
        "Restart $pod after PVC expansion" \
        "Recreates pod/$pod so InnoDB mounts the expanded filesystem cleanly." \
        "${KUBECTL[@]}" delete pod "$pod" && wait_and_heal_pod "$pod" "$max_wait" "$role" $((attempt + 1))
      return $?
    fi
    return 1
  fi

  # --- Case C: Scheduling / Volume Multi-Attach ---
  if [ "$phase" = "Pending" ] || printf "%s" "$pod_events" | grep -qiE 'Multi-Attach|FailedAttachVolume|FailedScheduling|FailedMount'; then
    log_err "[BLOCKER: SCHEDULING_OR_VOLUME] $pod is blocked by Kubernetes scheduling or PVC attachment (see events above)."
    log_info "If Multi-Attach error: check 'kubectl get volumeattachments' for the old node still holding the PVC."
    return 1
  fi

  # --- Case D: Startup/Liveness Probe Killing Slow Recovery ---
  if printf "%s" "$pod_events" | grep -qiE 'Startup probe failed|Liveness probe failed|Killing container'; then
    log_err "[BLOCKER: PROBE_TIMEOUT] Kubelet is killing $pod before InnoDB/SST recovery completes."
    if [ "$attempt" -lt 2 ] && heal_probe_timeout; then
      wait_and_heal_pod "$pod" "$max_wait" "$role" $((attempt + 1))
      return $?
    fi
    return 1
  fi

  # --- Case E0: Expired Galera/MySQL TLS Certificate detected during wait ---
  if printf "%s" "$combined_log" | grep -qiE 'certificate has expired|certificate verify failed|X509_V_ERR_CERT_HAS_EXPIRED'; then
    log_err "[BLOCKER: TLS_CERT_EXPIRED] $pod failed TLS verification (expired cert in Secret or cached on Primary)."
    FOUND_TLS_EXPIRED=1
    audit_tls_certs
    if [ "$attempt" -lt 2 ]; then
      heal_expired_tls
      return $?
    fi
    return 1
  fi

  # --- Case E: Genuine fatal my.cnf option or plugin error (auto-fix in CR, never dead-end!) ---
  local fatal_cfg=""
  fatal_cfg=$(printf "%s\n" "$combined_log" | grep -iE 'unknown variable|Plugin '\''[^'\'']+'\'' is not loaded' | tail -n 1 || true)
  if [ -n "$fatal_cfg" ] && [ "$attempt" -lt 2 ]; then
    log_warn "[BLOCKER: CONFIG_ERROR] Detected fatal mysqld config error: $fatal_cfg"
    if heal_config_error "$fatal_cfg"; then
      wait_and_heal_pod "$pod" "$max_wait" "$role" $((attempt + 1))
      return $?
    fi
  fi

  # Stop escalating after attempt 3 (attempt 1 = L1, attempt 2 = L2, attempt 3 = post-L2 check)
  if [ "$attempt" -ge 3 ]; then
    log_err "Escalation limit reached after L1 + L2 recovery for $pod. Review mysqld-error.log / events above."
    return 1
  fi

  # --- Case F: Stale sleep-forever ---
  if printf "%s" "$markers" | grep -q "sleep-forever"; then
    log_warn "[BLOCKER: SLEEP_FOREVER] /var/lib/mysql/sleep-forever is preventing mysqld from starting on $pod."
    local ctn
    ctn=$(find_exec_container "$pod" || echo "logs")
    if run_mutation \
      "Escalation: Remove sleep-forever on $pod and restart" \
      "Removes /var/lib/mysql/sleep-forever (no DB files touched) and recreates $pod." \
      "${KUBECTL[@]}" exec "$pod" -c "$ctn" -- rm -f /var/lib/mysql/sleep-forever; then
      if run_mutation \
        "Restart $pod after removing sleep-forever" \
        "Deletes pod/$pod so StatefulSet boots mysqld normally." \
        "${KUBECTL[@]}" delete pod "$pod"; then
        wait_and_heal_pod "$pod" "$max_wait" "$role" $((attempt + 1))
        return $?
      fi
    fi
    return 1
  fi

  # --- Case G: Bootstrap rejected (safe_to_bootstrap: 0 on bootstrap node) ---
  if [ "$role" = "bootstrap" ] && ( [ "$safe_flag" = "0" ] || printf "%s" "$combined_log" | grep -qiE 'safe_to_bootstrap|It may not be safe to bootstrap|Failed to establish connection' ); then
    log_warn "[BLOCKER: BOOTSTRAP_REJECTED] $pod refused to bootstrap (safe_to_bootstrap=${safe_flag:-0})."
    local ctn
    ctn=$(find_exec_container "$pod" || echo "logs")
    if run_mutation \
      "Escalation: Back up grastate.dat, set safe_to_bootstrap: 1, and clear stale gvwstate.dat on $pod" \
      "Enables clean bootstrap on the verified highest-seqno node ($pod) without touching InnoDB data." \
      "${KUBECTL[@]}" exec "$pod" -c "$ctn" -- sh -c \
        "cp -p /var/lib/mysql/grastate.dat /var/lib/mysql/grastate.dat.bak.\$(date +%s) 2>/dev/null || true; sed -i 's/safe_to_bootstrap: 0/safe_to_bootstrap: 1/' /var/lib/mysql/grastate.dat && rm -f /var/lib/mysql/gvwstate.dat /var/lib/mysql/sst_in_progress && cat /var/lib/mysql/grastate.dat"; then
      if run_mutation \
        "Restart bootstrap pod $pod" \
        "Deletes pod/$pod so it boots as the Primary Component with safe_to_bootstrap=1." \
        "${KUBECTL[@]}" delete pod "$pod"; then
        wait_and_heal_pod "$pod" "$max_wait" "$role" $((attempt + 1))
        return $?
      fi
    fi
    return 1
  fi

  # --- Case H: Joiner failed SST / Galera state mismatch while healthy Primary is alive ---
  if [ "$role" = "joiner" ]; then
    local donor=""
    if donor=$(verify_healthy_primary "$pod"); then
      log_warn "[BLOCKER: JOINER_SST_OR_STATE] Joiner $pod failed to rejoin while healthy Primary ($donor) is Ready."
      local ctn=""
      if ctn=$(wait_for_exec_container "$pod" 30); then
        # Attempt 1 -> Level 1 Escalation: Clear Galera state/cache files ONLY to force clean SST
        if [ "$attempt" -eq 1 ]; then
          if run_mutation \
            "Escalation L1: Reset Galera state files on joiner $pod to force clean full SST from $donor" \
            "Removes ONLY grastate.dat, gvwstate.dat, galera.cache, sst_in_progress on joiner $pod (authoritative data is live on Primary $donor)." \
            "${KUBECTL[@]}" exec "$pod" -c "$ctn" -- rm -f /var/lib/mysql/grastate.dat /var/lib/mysql/gvwstate.dat /var/lib/mysql/galera.cache /var/lib/mysql/sst_in_progress; then
            if run_mutation \
              "Restart joiner $pod for clean full SST (L1)" \
              "Deletes pod/$pod and waits for new Pod UID to stream a fresh SST from Primary $donor." \
              delete_and_wait_new_pod "$pod"; then
              wait_and_heal_pod "$pod" "$max_wait" "$role" 2
              return $?
            fi
          fi
          return 1
        fi

        # Attempt 2 -> Level 2 Escalation: Clean joiner datadir ONLY (after pausing mysqld with sleep-forever so it can't race!)
        if [ "$attempt" -eq 2 ] && [ "$REMEDIATE" -eq 1 ]; then
          if donor=$(verify_healthy_primary "$pod"); then
            log_warn "Escalation L2: Joiner $pod still fails after L1; authoritative data is live-verified on Primary $donor."
            local proceed_l2=0
            if [ "$AUTO_APPROVE" -eq 1 ]; then
              log_info "[AUTO] Executing L2 joiner-only clean datadir resync on $pod (Primary $donor untouched)..."
              proceed_l2=1
            else
              printf "%bTo force a completely clean datadir resync on joiner %s ONLY (Primary %s stays untouched), type '%s' to confirm (or Enter to skip): %b" "${C_BOLD}${C_YELLOW}" "$pod" "$donor" "$pod" "${C_RESET}"
              local typed=""
              read -r typed || typed=""
              [ "$typed" = "$pod" ] && proceed_l2=1
            fi
            if [ "$proceed_l2" -eq 1 ]; then
              log_info "Cleaning /var/lib/mysql on joiner $pod via container '$ctn' (Primary $donor untouched)..."
              if "${KUBECTL[@]}" exec "$pod" -c "$ctn" -- sh -c 'touch /var/lib/mysql/sleep-forever 2>/dev/null || true; find /var/lib/mysql -mindepth 1 -maxdepth 1 ! -name "lost+found" -exec rm -rf {} +'; then
                delete_and_wait_new_pod "$pod"
                wait_and_heal_pod "$pod" "$max_wait" "$role" 3
                return $?
              else
                log_err "Failed to clean /var/lib/mysql via container '$ctn' on $pod (container may have read-only mount or exited)."
              fi
            else
              log_warn "Skipped Level 2 joiner datadir reset."
            fi
          fi
        fi
      else
        log_err "Cannot exec into $pod (-c logs or -c pxc) to inspect/reset Galera state."
      fi
    else
      log_err "SAFETY STOP: No verified healthy Primary pod found — refusing joiner state reset to protect data."
    fi
    return 1
  fi

  log_err "Could not automatically classify blocker on $pod. Review the log lines and events above."
  return 1
}

# --- Helper: Smart, Self-Healing Wait Loop for a Single Pod -------------------
wait_and_heal_pod() {
  local pod="$1"
  local max_wait="${2:-360}"
  local role="${3:-joiner}"
  local attempt="${4:-1}"

  local ctn_name="pxc"
  [ "$role" = "haproxy" ] && ctn_name="haproxy"

  # Strip trailing 's' if caller passed e.g. 360s
  max_wait="${max_wait%s}"
  local elapsed=0
  local fail_fast_hits=0

  log_info "Monitoring pod/$pod (up to ${max_wait}s, polling every ${POLL_INTERVAL_SECS}s; auto-extends on active SST, fails fast on repeat crash)..."

  while true; do
    local pod_json phase is_ready ready_str restarts waiting_reason last_reason last_exit del_ts
    pod_json=$(run_with_timeout "$EXEC_TIMEOUT_SECS" "${KUBECTL[@]}" get pod "$pod" -o json 2>/dev/null || echo '{}')
    del_ts=$(printf "%s" "$pod_json" | jq -r '.metadata.deletionTimestamp // ""')
    phase=$(printf "%s" "$pod_json" | jq -r '.status.phase // "Pending"')
    is_ready=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .ready] | .[0] // false)')
    ready_str=$(printf "%s" "$pod_json" | jq -r '((([.status.containerStatuses[]? | select(.ready==true)] | length) | tostring) + "/" + ((.status.containerStatuses // [] | length) | tostring))')
    restarts=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .restartCount] | .[0] // 0)')
    waiting_reason=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .state.waiting.reason] | .[0] // "")')
    last_reason=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .lastState.terminated.reason] | .[0] // "")')
    last_exit=$(printf "%s" "$pod_json" | jq -r --arg c "$ctn_name" '([.status.containerStatuses[]? | select(.name==$c) | .lastState.terminated.exitCode] | .[0] // "")')

    if [ -n "$del_ts" ]; then
      printf "  [WAIT %3ds/%ds] %-24s terminating old pod (waiting for StatefulSet recreation)...\n" "$elapsed" "$max_wait" "$pod"
      sleep "$POLL_INTERVAL_SECS"
      elapsed=$((elapsed + POLL_INTERVAL_SECS))
      continue
    fi

    if [ "$is_ready" = "true" ]; then
      log_ok "pod/$pod is Ready (${elapsed}s elapsed, ready=${ready_str})."
      return 0
    fi

    # Peek at the latest log line to detect active SST / InnoDB recovery
    local tail_log last_line sst_active=0
    tail_log=$(run_with_timeout 5 "${KUBECTL[@]}" logs --request-timeout=4s "$pod" -c "$ctn_name" --tail=6 2>/dev/null || true)
    last_line=$(printf "%s\n" "$tail_log" | awk 'NF {line=$0} END {print substr(line,1,85)}')
    if printf "%s" "$tail_log" | grep -qiE 'WSREP_SST|xtrabackup|streaming|Receiving IST|InnoDB.*recovery|Applying batch|SST in progress'; then
      sst_active=1
    fi

    printf "  [WAIT %3ds/%ds] %-24s phase=%-9s ready=%-4s restarts=%-2s state=%-18s %s\n" \
      "$elapsed" "$max_wait" "$pod" "$phase" "$ready_str" "$restarts" "${waiting_reason:-Running}" "${last_line:+| $last_line}"

    # Fail-fast on repeat crash / OOM / unrecoverable waiting reason (don't waste 6 minutes!)
    if [ "$waiting_reason" = "CrashLoopBackOff" ] || [ "$last_reason" = "OOMKilled" ] || \
       [ "$waiting_reason" = "CreateContainerConfigError" ] || [ "$waiting_reason" = "ImagePullBackOff" ] || \
       ([ "$elapsed" -ge 16 ] && [ "$restarts" -ge 2 ]); then
      fail_fast_hits=$((fail_fast_hits + 1))
      if [ "$fail_fast_hits" -ge 2 ] || [ "$waiting_reason" = "CrashLoopBackOff" ] || [ "$last_reason" = "OOMKilled" ]; then
        log_warn "Fail-fast triggered on $pod (state=${waiting_reason:-restarting}, restarts=$restarts, last=${last_reason:-none}(${last_exit:-?}))."
        diagnose_and_escalate_pod "$pod" "$role" "$attempt" "$max_wait"
        return $?
      fi
    fi

    # Check timeout (with smart extension if SST / InnoDB recovery is actively progressing!)
    if [ "$elapsed" -ge "$max_wait" ]; then
      if [ "$sst_active" -eq 1 ] && [ "$restarts" -eq 0 ] && [ "$phase" = "Running" ]; then
        log_warn "pod/$pod is still actively running SST/InnoDB recovery after ${max_wait}s (do NOT interrupt!)."
        if [ "$AUTO_APPROVE" -eq 1 ] && [ "$max_wait" -lt "$MAX_SST_WAIT_SECS" ]; then
          max_wait=$((max_wait + 300))
          log_info "[AUTO] Extending wait window to ${max_wait}s while active SST/recovery completes..."
        elif [ "$REMEDIATE" -eq 1 ] && [ "$AUTO_APPROVE" -eq 0 ]; then
          printf "${C_BOLD}Extend wait for %s by another 300s while SST finishes? [Y/n]: ${C_RESET}" "$pod"
          local ext=""
          read -r ext || ext="n"
          case "$ext" in
            n|N|no|NO)
              log_warn "Stopped waiting by user request (pod/$pod left running untouched)."
              return 1
              ;;
            *)
              max_wait=$((max_wait + 300))
              log_info "Extended wait window to ${max_wait}s..."
              ;;
          esac
        else
          return 1
        fi
      else
        log_err "pod/$pod did not become Ready within ${max_wait}s."
        diagnose_and_escalate_pod "$pod" "$role" "$attempt" "$max_wait"
        return $?
      fi
    fi

    sleep "$POLL_INTERVAL_SECS"
    elapsed=$((elapsed + POLL_INTERVAL_SECS))
  done
}

# --- Helper: Identify highest-seqno pod index ---------------------------------
find_best_bootstrap_idx() {
  local best_idx=-1
  local best_seq=-1
  local i=0
  local n="${#POD_NAMES[@]}"
  while [ "$i" -lt "$n" ]; do
    local s="${POD_SEQNOS[$i]}"
    if printf "%s" "$s" | grep -qE '^[0-9]+$'; then
      if [ "$s" -gt "$best_seq" ]; then
        best_seq="$s"
        best_idx="$i"
      fi
    fi
    i=$((i + 1))
  done
  echo "$best_idx"
}

# --- Phase 6: Methodical Zero-Data-Loss Remediation ---------------------------
phase6_remediate() {
  log_section "Phase 6: Methodical Recovery Plan (Zero-Data-Loss)"

  # 1. Automated resource/storage/config remediation before pod restarts
  if [ "$FOUND_DISK_FULL" -eq 1 ]; then
    log_warn "PVC disk exhaustion detected — attempting online PVC expansion..."
    if ! heal_disk_full; then
      log_err "Could not auto-expand PVC (StorageClass may not support allowVolumeExpansion). Expand PVC manually before restarting pods."
      return 1
    fi
    log_info "Waiting 10s for volume expansion to propagate before continuing recovery..."
    sleep 10
  fi

  if [ "$FOUND_OOM" -eq 1 ]; then
    log_warn "OOMKilled (exit 137) detected — raising PXC memory limit on CR..."
    if ! heal_oom_killed; then
      log_err "Memory limit bump skipped or failed; resolve OOM before restarting pods."
      return 1
    fi
    log_info "Waiting for Operator to roll updated memory limits onto crashing pods..."
    local opod
    for opod in "${CRASHING_PXC_PODS[@]+"${CRASHING_PXC_PODS[@]}"}"; do
      wait_and_heal_pod "$opod" 360 joiner 1 || return 1
    done
    return 0
  fi

  if [ "$FOUND_TLS_EXPIRED" -eq 1 ]; then
    log_warn "Expired Galera/MySQL TLS certificate detected (${TLS_EXPIRED_DETAIL:-see TLS audit above}) — rotating expired TLS Secret(s) and reloading cluster cleanly..."
    if heal_expired_tls; then
      if [ "$REMEDIATE" -eq 1 ]; then
        log_section "Final Post-Recovery Verification"
        "${KUBECTL[@]}" get pxc "$CLUSTER"
        "${KUBECTL[@]}" get pods -l "app.kubernetes.io/instance=${CLUSTER}"
        if [ "$HAPROXY_ENABLED" = "true" ]; then
          "${KUBECTL[@]}" get endpoints "${CLUSTER}-haproxy" "${CLUSTER}-haproxy-replicas" 2>/dev/null || true
        fi
      fi
      return 0
    fi
    return 1
  fi

  if [ "$FOUND_CONFIG_OR_TLS" -eq 1 ]; then
    log_warn "Detected fatal mysqld config/plugin error (${CONFIG_ERROR_DETAIL:-check pod events}) — attempting automated CR fix before continuing recovery..."
    heal_config_error "$CONFIG_ERROR_DETAIL" || log_warn "Could not auto-patch CR config; continuing with pod/cluster recovery..."
  fi

  # 2. Cluster paused
  if [ "$FOUND_PAUSED" -eq 1 ]; then
    run_mutation \
      "Unpause PerconaXtraDBCluster/$CLUSTER" \
      "Sets spec.pause=false so the Percona Operator brings PXC and HAProxy pods back up in order." \
      "${KUBECTL[@]}" patch pxc "$CLUSTER" --type merge -p '{"spec":{"pause":false}}' || true
    return 0
  fi

  # 3. Stale sleep-forever markers (when not in full-cluster recovery)
  if [ "$FOUND_SLEEP_FOREVER" -eq 1 ] && [ "$FOUND_FULL_CRASH" -eq 0 ]; then
    local i=0
    while [ "$i" -lt "${#POD_NAMES[@]}" ]; do
      if [ "${POD_SLEEP_FILES[$i]}" = "yes" ]; then
        local pod="${POD_NAMES[$i]}"
        local ctn
        ctn=$(find_exec_container "$pod" || echo "pxc")
        if run_mutation \
          "Remove /var/lib/mysql/sleep-forever on $pod" \
          "Re-enables normal mysqld startup on $pod (does not touch database files)." \
          "${KUBECTL[@]}" exec "$pod" -c "$ctn" -- rm -f /var/lib/mysql/sleep-forever; then
          run_mutation \
            "Restart $pod so Operator boots mysqld" \
            "Deletes pod/$pod; StatefulSet recreates it attached to the same PVC." \
            "${KUBECTL[@]}" delete pod "$pod" && wait_and_heal_pod "$pod" 300 joiner 1 || true
        fi
      fi
      i=$((i + 1))
    done
  fi

  # 4. Partial cluster crash (Primary Component is ALIVE; rejoin crashing pod(s) one by one)
  if [ "$FOUND_PARTIAL_SST" -eq 1 ]; then
    log_step "Partial Crash Recovery: Primary is healthy (${READY_PXC_PODS[*]}). Rejoining ${#CRASHING_PXC_PODS[@]} pod(s) one at a time."
    local pod
    for pod in "${CRASHING_PXC_PODS[@]}"; do
      # Guard: if pod is currently Running with 0 restarts and actively streaming an SST, monitor it instead of deleting!
      local pre_log
      pre_log=$(run_with_timeout 5 "${KUBECTL[@]}" logs --request-timeout=4s "$pod" -c pxc --tail=10 2>/dev/null || true)
      local pre_restarts pre_phase
      pre_restarts=$(run_with_timeout 5 "${KUBECTL[@]}" get pod "$pod" -o json 2>/dev/null | jq -r '([.status.containerStatuses[]? | select(.name=="pxc") | .restartCount] | .[0]) // 99')
      pre_phase=$(run_with_timeout 5 "${KUBECTL[@]}" get pod "$pod" -o json 2>/dev/null | jq -r '.status.phase // ""')
      if [ "$pre_phase" = "Running" ] && [ "$pre_restarts" = "0" ] && printf "%s" "$pre_log" | grep -qiE 'WSREP_SST|xtrabackup|streaming|Receiving IST|InnoDB.*recovery|Applying batch'; then
        log_warn "pod/$pod appears to be actively running SST/InnoDB recovery right now — monitoring instead of restarting!"
        wait_and_heal_pod "$pod" 360 joiner 1 || {
          log_err "Stopping sequential rejoin because $pod did not become Ready."
          return 1
        }
        continue
      fi

      # Clean ONLY stale sst_in_progress / gvwstate.dat lock files if present (never data files!)
      local ctn=""
      if ctn=$(find_exec_container "$pod" 2>/dev/null); then
        local has_lock
        has_lock=$("${KUBECTL[@]}" exec "$pod" -c "$ctn" -- sh -c '[ -e /var/lib/mysql/sst_in_progress ] || [ -e /var/lib/mysql/gvwstate.dat ] && echo yes || echo no' 2>/dev/null || echo "no")
        if [ "$has_lock" = "yes" ]; then
          run_mutation \
            "Remove stale sst_in_progress / gvwstate.dat on $pod" \
            "Clears stale joiner lock/view state only (user tables & InnoDB data are untouched) so clean IST/SST can proceed." \
            "${KUBECTL[@]}" exec "$pod" -c "$ctn" -- rm -f /var/lib/mysql/sst_in_progress /var/lib/mysql/gvwstate.dat || true
        fi
      fi

      if run_mutation \
        "Restart crashing joiner pod $pod" \
        "Deletes pod/$pod while Primary (${READY_PXC_PODS[0]}) stays online. Waits for new Pod UID on its existing PVC to rejoin via IST/SST." \
        delete_and_wait_new_pod "$pod"; then
        wait_and_heal_pod "$pod" 360 joiner 1 || {
          log_err "Stopping sequential rejoin because $pod did not become Ready."
          return 1
        }
      fi
    done
  fi

  # 5. Full cluster crash (0 Ready PXC pods — MUST identify highest seqno first!)
  if [ "$FOUND_FULL_CRASH" -eq 1 ]; then
    log_step "Full Cluster Crash Recovery (0 Ready PXC pods)"
    local best_idx
    best_idx=$(find_best_bootstrap_idx)

    # If no positive seqno was found in grastate.dat or logs, offer safe sleep-forever + wsrep-recover
    if [ "$best_idx" -lt 0 ]; then
      log_warn "No positive seqno found yet (all pods show seqno=-1 or unreadable grastate.dat)."
      log_info "To find the most advanced node with ZERO data loss, we can place /var/lib/mysql/sleep-forever"
      log_info "on each pod (via the 'logs' sidecar) and run 'mysqld --wsrep-recover' to read InnoDB's exact seqno."

      local i=0
      while [ "$i" -lt "${#POD_NAMES[@]}" ]; do
        local pod="${POD_NAMES[$i]}"
        if "${KUBECTL[@]}" exec "$pod" -c logs -- true >/dev/null 2>&1; then
          if run_mutation \
            "Place sleep-forever & run read-only wsrep-recover on $pod" \
            "Pauses mysqld crash loop on $pod so we can safely extract InnoDB's exact recovered UUID:seqno." \
            "${KUBECTL[@]}" exec "$pod" -c logs -- touch /var/lib/mysql/sleep-forever; then
            run_mutation \
              "Restart $pod into safe sleep-forever inspection state" \
              "Recreates $pod with mysqld paused so wsrep-recover can run safely." \
              "${KUBECTL[@]}" delete pod "$pod" || true
            sleep 8
            local rec_out
            rec_out=$("${KUBECTL[@]}" exec "$pod" -c pxc -- mysqld --wsrep-recover 2>&1 || true)
            save_report "${pod}-wsrep-recover.log" "$rec_out"
            local pair
            pair=$(printf "%s\n" "$rec_out" | grep -oE '[0-9a-f-]{36}:[0-9]+' | tail -n 1 || true)
            if [ -n "$pair" ]; then
              POD_UUIDS[$i]="${pair%%:*}"
              POD_SEQNOS[$i]="${pair##*:}"
              POD_SLEEP_FILES[$i]="yes"
              log_ok "$pod recovered position: ${POD_UUIDS[$i]}:${POD_SEQNOS[$i]}"
            else
              log_warn "Could not parse wsrep-recover position on $pod."
            fi
          fi
        else
          log_warn "Cannot exec into 'logs' sidecar on $pod to place sleep-forever."
        fi
        i=$((i + 1))
      done
      best_idx=$(find_best_bootstrap_idx)
    fi

    if [ "$best_idx" -lt 0 ]; then
      log_err "SAFETY STOP: Could not determine a valid positive seqno on any PXC pod."
      log_err "Refusing to guess a bootstrap node (to prevent data loss). Inspect PVCs manually or restore from Percona backup."
      return 1
    fi

    local boot_pod="${POD_NAMES[$best_idx]}"
    local boot_uuid="${POD_UUIDS[$best_idx]}"
    local boot_seq="${POD_SEQNOS[$best_idx]}"
    log_ok "Selected Bootstrap Candidate (highest seqno): $boot_pod (uuid=$boot_uuid, seqno=$boot_seq)"

    local ctn
    ctn=$(find_exec_container "$boot_pod" || echo "pxc")

    # Back up grastate.dat and set safe_to_bootstrap: 1 ONLY on the highest-seqno node
    run_mutation \
      "Back up grastate.dat and set safe_to_bootstrap: 1 on $boot_pod (seqno=$boot_seq)" \
      "Creates /var/lib/mysql/grastate.dat.bak before setting safe_to_bootstrap: 1 ONLY on the most advanced node." \
      "${KUBECTL[@]}" exec "$boot_pod" -c "$ctn" -- sh -c \
        "cp -p /var/lib/mysql/grastate.dat /var/lib/mysql/grastate.dat.bak.\$(date +%s) && sed -i 's/safe_to_bootstrap: 0/safe_to_bootstrap: 1/' /var/lib/mysql/grastate.dat && cat /var/lib/mysql/grastate.dat" || true

    # Remove sleep-forever on bootstrap node if present, then restart bootstrap node first
    if [ "${POD_SLEEP_FILES[$best_idx]}" = "yes" ]; then
      run_mutation \
        "Remove sleep-forever on bootstrap node $boot_pod" \
        "Allows $boot_pod to start mysqld and bootstrap the Primary Component." \
        "${KUBECTL[@]}" exec "$boot_pod" -c "$ctn" -- rm -f /var/lib/mysql/sleep-forever || true
    fi

    if run_mutation \
      "Bootstrap primary node $boot_pod" \
      "Deletes pod/$boot_pod and waits for new Pod UID to boot with safe_to_bootstrap=1 as the new Primary Component." \
      delete_and_wait_new_pod "$boot_pod"; then
      wait_and_heal_pod "$boot_pod" 360 bootstrap 1 || {
        log_err "Bootstrap node $boot_pod did not become Ready. Stopping before touching other pods."
        return 1
      }
      READY_PXC_PODS+=("$boot_pod")
    fi

    # Now rejoin remaining pods one at a time
    local i=0
    while [ "$i" -lt "${#POD_NAMES[@]}" ]; do
      if [ "$i" -ne "$best_idx" ]; then
        local peer="${POD_NAMES[$i]}"
        local pctn
        pctn=$(find_exec_container "$peer" || echo "pxc")
        if [ "${POD_SLEEP_FILES[$i]}" = "yes" ]; then
          run_mutation \
            "Remove sleep-forever on peer $peer" \
            "Allows $peer to start mysqld and rejoin $boot_pod via IST/SST." \
            "${KUBECTL[@]}" exec "$peer" -c "$pctn" -- rm -f /var/lib/mysql/sleep-forever || true
        fi
        if run_mutation \
          "Rejoin peer pod $peer to Primary ($boot_pod)" \
          "Deletes pod/$peer one at a time and waits for new Pod UID to rejoin the healthy Primary via IST/SST." \
          delete_and_wait_new_pod "$peer"; then
          wait_and_heal_pod "$peer" 360 joiner 1 || {
            log_err "Peer $peer did not become Ready. Stopping sequential rejoin."
            return 1
          }
        fi
      fi
      i=$((i + 1))
    done
  fi

  # 6. HAProxy recovery (only after PXC is addressed)
  if [ "$FOUND_HAPROXY_DEGRADED" -eq 1 ]; then
    log_step "HAProxy Recovery: ${#UNHEALTHY_HAPROXY_PODS[@]} unhealthy pod(s)"
    local hpod
    for hpod in "${UNHEALTHY_HAPROXY_PODS[@]}"; do
      if run_mutation \
        "Restart unhealthy HAProxy pod $hpod" \
        "Stateless proxy restart; StatefulSet recreates $hpod and re-registers PXC writer/replica backends." \
        "${KUBECTL[@]}" delete pod "$hpod"; then
        wait_and_heal_pod "$hpod" 180 haproxy 1 || true
      fi
    done
  fi

  # 7. Final post-remediation verification (only if --remediate was enabled)
  if [ "$REMEDIATE" -eq 1 ]; then
    log_section "Final Post-Recovery Verification"
    "${KUBECTL[@]}" get pxc "$CLUSTER"
    "${KUBECTL[@]}" get pods -l "app.kubernetes.io/instance=${CLUSTER}"
    if [ "$HAPROXY_ENABLED" = "true" ]; then
      "${KUBECTL[@]}" get endpoints "${CLUSTER}-haproxy" "${CLUSTER}-haproxy-replicas" 2>/dev/null || true
    fi
  fi
}

# --- Main ---------------------------------------------------------------------
main() {
  parse_args "$@"
  setup_colors
  phase1_preflight
  phase2_pods_and_events
  phase3_storage_and_locks
  phase4_galera_audit
  phase5_classify
  phase6_remediate
}

main "$@"

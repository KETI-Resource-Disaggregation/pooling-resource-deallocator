#!/usr/bin/env bash
# run_baseline.sh — 내부 시험 Baseline: GPU Pod lifecycle measurement
# Usage: bash run_baseline.sh [N=20]
#
# Measures each stage from Pod A inference end → Pod B first inference start.
# Outputs: results/baseline_results.csv

set -euo pipefail

N="${1:-20}"
NAMESPACE="default"
RESULTS_DIR="$(cd "$(dirname "$0")" && pwd)/results"
OUT_CSV="${RESULTS_DIR}/baseline_results.csv"
WARMUP=3
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

mkdir -p "${RESULTS_DIR}"

# ── Helpers ──────────────────────────────────────────────────────────────────

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%S)Z] $*"; }
err() { echo "[ERROR] $*" >&2; }

# Convert ISO8601 string → epoch milliseconds (integer)
# Returns "N/A" on failure
iso_to_ms() {
    python3 - "$1" <<'EOF'
import sys, re, datetime

s = sys.argv[1] if len(sys.argv) > 1 else ""
if not s or s == "N/A":
    print("N/A"); sys.exit(0)

# Normalise timezone marker
s = s.replace("Z", "+00:00")

# Strip sub-microsecond digits (K8s sometimes emits 9 decimal digits)
s = re.sub(r'(\.\d{6})\d+', r'\1', s)

try:
    dt = datetime.datetime.fromisoformat(s)
except Exception:
    print("N/A"); sys.exit(0)

if dt.tzinfo is None:
    dt = dt.replace(tzinfo=datetime.timezone.utc)

print(int(dt.timestamp() * 1000))
EOF
}

# epoch-ms subtraction; either operand may be "N/A"
delta_ms() {
    local a="$1" b="$2"
    if [[ "$a" == "N/A" || "$b" == "N/A" ]]; then echo "N/A"; return; fi
    python3 -c "print($b - $a)"
}

# Poll until pod.status.phase == target_phase
# Returns 0 on success, 1 on timeout or Failed
wait_pod_phase() {
    local pod="$1" phase="$2" timeout="${3:-300}"
    local deadline=$(( $(date +%s) + timeout ))
    while true; do
        local cur
        cur=$(kubectl get pod "${pod}" -n "${NAMESPACE}" \
              -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        [[ "${cur}" == "${phase}" ]] && return 0
        [[ "${cur}" == "Failed" ]] && {
            err "Pod ${pod} Failed"
            kubectl logs "${pod}" -n "${NAMESPACE}" 2>/dev/null | tail -20 >&2 || true
            return 1
        }
        (( $(date +%s) >= deadline )) && {
            err "Timeout (${timeout}s) waiting for ${pod} phase=${phase}"
            kubectl describe pod "${pod}" -n "${NAMESPACE}" 2>/dev/null | tail -20 >&2 || true
            return 1
        }
        sleep 0.5
    done
}

# Poll pod logs for a tag, returns ISO timestamp found or "N/A"
wait_log_tag() {
    local pod="$1" tag="$2" timeout="${3:-300}"
    local deadline=$(( $(date +%s) + timeout ))
    while true; do
        local val
        val=$(kubectl logs "${pod}" -n "${NAMESPACE}" 2>/dev/null \
              | grep -m1 "${tag}" \
              | grep -oP '\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z' \
              || echo "")
        [[ -n "${val}" ]] && echo "${val}" && return 0
        # bail early if pod failed
        local phase
        phase=$(kubectl get pod "${pod}" -n "${NAMESPACE}" \
                -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        [[ "${phase}" == "Failed" ]] && echo "N/A" && return 1
        (( $(date +%s) >= deadline )) && echo "N/A" && return 1
        sleep 0.5
    done
}

# Extract first matching ISO ts from pod logs (post-completion)
get_log_ts() {
    local pod="$1" tag="$2"
    kubectl logs "${pod}" -n "${NAMESPACE}" 2>/dev/null \
      | grep -m1 "${tag}" \
      | grep -oP '\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z' \
      || echo "N/A"
}

# Get timestamp of the first K8s event with given reason for a pod
get_event_ts() {
    local pod="$1" reason="$2"
    local raw
    # Capture kubectl output first to avoid pipe+heredoc conflict under pipefail
    raw=$(kubectl get events -n "${NAMESPACE}" \
        --field-selector "involvedObject.name=${pod}" \
        -o json 2>/dev/null) || raw=""
    [[ -z "$raw" ]] && echo "N/A" && return 0
    echo "$raw" | python3 -c "
import json, sys
content = sys.stdin.read().strip()
if not content:
    print('N/A'); sys.exit(0)
try:
    data = json.loads(content)
except Exception:
    print('N/A'); sys.exit(0)
reason = '$reason'
best = None
for e in data.get('items', []):
    if e.get('reason', '') != reason:
        continue
    ts = e.get('eventTime') or e.get('lastTimestamp') or ''
    if ts and (best is None or ts < best):
        best = ts
print(best if best else 'N/A')
" 2>/dev/null || echo "N/A"
}

# Delete pods (no-op if missing)
cleanup_pods() {
    local suffix="$1"
    kubectl delete pod "kraken-a-${suffix}" "kraken-b-${suffix}" \
        -n "${NAMESPACE}" --ignore-not-found --wait=false 2>/dev/null || true
}

# Apply pod template (replaces __POD_NAME__)
apply_pod() {
    local name="$1"
    sed "s/__POD_NAME__/${name}/g" "${SCRIPT_DIR}/inference_pod.yaml" \
      | kubectl apply -f - -n "${NAMESPACE}"
}

# ── Setup ────────────────────────────────────────────────────────────────────

log "Creating inference script ConfigMap (kraken-inference-script)..."
kubectl create configmap kraken-inference-script \
    --from-file=inference_script.py="${SCRIPT_DIR}/inference_script.py" \
    -n "${NAMESPACE}" \
    --dry-run=client -o yaml \
  | kubectl apply -f -
log "ConfigMap ready."

# CSV header
cat > "${OUT_CSV}" <<'HDR'
iteration,warmup,pod_a_apply_ms,pod_a_scheduled_ms,pod_a_container_started_ms,pod_a_inference_start_ms,pod_a_inference_end_ms,pod_a_exit_logged_ms,pod_a_container_finished_ms,pod_a_phase_succeeded_ms,pod_b_apply_ms,pod_b_scheduled_ms,pod_b_container_started_ms,pod_b_inference_start_ms,kubelet_detection_ms,scheduling_decision_ms,container_creation_ms,init_to_inference_ms,total_turnaround_ms
HDR

# ── Main loop ────────────────────────────────────────────────────────────────

PASS=0
FAIL=0

for i in $(seq 1 "${N}"); do
    SUFFIX=$(printf "%03d" "${i}")
    POD_A="kraken-a-${SUFFIX}"
    POD_B="kraken-b-${SUFFIX}"
    IS_WARMUP=$(( i <= WARMUP ? 1 : 0 ))

    log "══════════════════════════════════════════"
    log "Iteration ${i}/${N}  warmup=${IS_WARMUP}"
    log "══════════════════════════════════════════"

    cleanup_pods "${SUFFIX}" 2>/dev/null || true

    # ── Pod A ────────────────────────────────────────────────────────────────
    T_POD_A_APPLY=$(date +%s%3N)
    apply_pod "${POD_A}"
    log "Pod A ${POD_A} submitted"

    if ! wait_pod_phase "${POD_A}" "Succeeded" 300; then
        err "Iteration ${i}: Pod A did not succeed — skipping"
        cleanup_pods "${SUFFIX}"
        FAIL=$(( FAIL + 1 ))
        continue
    fi
    log "Pod A Succeeded"

    # Collect Pod A timestamps from API + logs
    POD_A_SCHEDULED_ISO=$(get_event_ts "${POD_A}" "Scheduled")
    # containerStatuses[0].state.terminated.startedAt = when container process began
    POD_A_STARTED_ISO=$(kubectl get pod "${POD_A}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.containerStatuses[0].state.terminated.startedAt}' \
        2>/dev/null || echo "N/A")
    [[ -z "${POD_A_STARTED_ISO}" ]] && POD_A_STARTED_ISO="N/A"

    POD_A_INFER_START_ISO=$(get_log_ts "${POD_A}" "T_INFER_START")
    POD_A_INFER_END_ISO=$(get_log_ts "${POD_A}" "T_INFER_END")
    POD_A_EXIT_ISO=$(get_log_ts "${POD_A}" "T_EXIT")

    # finishedAt = when kubelet recorded container exit
    POD_A_FINISHED_ISO=$(kubectl get pod "${POD_A}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.containerStatuses[0].state.terminated.finishedAt}' \
        2>/dev/null || echo "N/A")
    [[ -z "${POD_A_FINISHED_ISO}" ]] && POD_A_FINISHED_ISO="N/A"

    # Use Ready condition lastTransitionTime as "phase succeeded" timestamp
    POD_A_SUCCEEDED_ISO=$(kubectl get pod "${POD_A}" -n "${NAMESPACE}" \
        -o jsonpath="{.status.conditions[?(@.type=='Ready')].lastTransitionTime}" \
        2>/dev/null || echo "N/A")
    [[ -z "${POD_A_SUCCEEDED_ISO}" ]] && POD_A_SUCCEEDED_ISO="${POD_A_FINISHED_ISO}"

    log "  Pod A: infer_start=${POD_A_INFER_START_ISO} infer_end=${POD_A_INFER_END_ISO} finished=${POD_A_FINISHED_ISO}"

    # ── Pod B (submit immediately after Pod A Succeeded) ──────────────────────
    T_POD_B_APPLY=$(date +%s%3N)
    apply_pod "${POD_B}"
    log "Pod B ${POD_B} submitted at $(date -u +%T.%3N)"

    # Wait for Pod B's inference start log (most important timestamp)
    POD_B_INFER_START_ISO=$(wait_log_tag "${POD_B}" "T_INFER_START" 300)
    log "Pod B first inference: ${POD_B_INFER_START_ISO}"

    # Let Pod B finish (best-effort)
    wait_pod_phase "${POD_B}" "Succeeded" 300 || true

    # Collect Pod B timestamps
    # nodeName bypasses kube-scheduler so Scheduled event is absent;
    # fall back to PodScheduled condition (set when kubelet accepts the bind)
    POD_B_SCHEDULED_ISO=$(get_event_ts "${POD_B}" "Scheduled")
    if [[ "${POD_B_SCHEDULED_ISO}" == "N/A" ]]; then
        POD_B_SCHEDULED_ISO=$(kubectl get pod "${POD_B}" -n "${NAMESPACE}" \
            -o jsonpath="{.status.conditions[?(@.type=='PodScheduled')].lastTransitionTime}" \
            2>/dev/null || echo "N/A")
        [[ -z "${POD_B_SCHEDULED_ISO}" ]] && POD_B_SCHEDULED_ISO="N/A"
    fi
    POD_B_STARTED_ISO=$(kubectl get pod "${POD_B}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.containerStatuses[0].state.terminated.startedAt}' \
        2>/dev/null || echo "N/A")
    [[ -z "${POD_B_STARTED_ISO}" ]] && \
        POD_B_STARTED_ISO=$(kubectl get pod "${POD_B}" -n "${NAMESPACE}" \
            -o jsonpath='{.status.containerStatuses[0].state.running.startedAt}' \
            2>/dev/null || echo "N/A")
    [[ -z "${POD_B_STARTED_ISO}" ]] && POD_B_STARTED_ISO="N/A"

    # ── Convert to epoch-ms ───────────────────────────────────────────────────
    T_A_SCHED=$(iso_to_ms "${POD_A_SCHEDULED_ISO}")
    T_A_STARTED=$(iso_to_ms "${POD_A_STARTED_ISO}")
    T_A_INFER_START=$(iso_to_ms "${POD_A_INFER_START_ISO}")
    T_A_INFER_END=$(iso_to_ms "${POD_A_INFER_END_ISO}")
    T_A_EXIT=$(iso_to_ms "${POD_A_EXIT_ISO}")
    T_A_FIN=$(iso_to_ms "${POD_A_FINISHED_ISO}")
    T_A_SUCC=$(iso_to_ms "${POD_A_SUCCEEDED_ISO}")
    T_B_SCHED=$(iso_to_ms "${POD_B_SCHEDULED_ISO}")
    T_B_STARTED=$(iso_to_ms "${POD_B_STARTED_ISO}")
    T_B_INFER_START=$(iso_to_ms "${POD_B_INFER_START_ISO}")

    # ── Phase durations ───────────────────────────────────────────────────────
    # ② kubelet_detection: container finishedAt → phase Succeeded
    KUBELET_DETECT=$(delta_ms "${T_A_FIN}" "${T_A_SUCC}")
    # ⑥ scheduling_decision: Pod B apply → Scheduled event
    SCHED_DECISION=$(delta_ms "${T_POD_B_APPLY}" "${T_B_SCHED}")
    # ⑦ container_creation: Pod B Scheduled → container startedAt
    CONT_CREATE=$(delta_ms "${T_B_SCHED}" "${T_B_STARTED}")
    # ⑧ init_to_inference: container startedAt → T_INFER_START
    INIT_TO_INFER=$(delta_ms "${T_B_STARTED}" "${T_B_INFER_START}")
    # Total: Pod A T_INFER_END → Pod B T_INFER_START
    TOTAL=$(delta_ms "${T_A_INFER_END}" "${T_B_INFER_START}")

    log "  kubelet_detect=${KUBELET_DETECT}ms  sched=${SCHED_DECISION}ms  container_create=${CONT_CREATE}ms  init_infer=${INIT_TO_INFER}ms  TOTAL=${TOTAL}ms"

    # ── Write CSV row ─────────────────────────────────────────────────────────
    echo "${i},${IS_WARMUP},${T_POD_A_APPLY},${T_A_SCHED},${T_A_STARTED},${T_A_INFER_START},${T_A_INFER_END},${T_A_EXIT},${T_A_FIN},${T_A_SUCC},${T_POD_B_APPLY},${T_B_SCHED},${T_B_STARTED},${T_B_INFER_START},${KUBELET_DETECT},${SCHED_DECISION},${CONT_CREATE},${INIT_TO_INFER},${TOTAL}" \
        >> "${OUT_CSV}"

    # ── Cleanup ───────────────────────────────────────────────────────────────
    cleanup_pods "${SUFFIX}"
    PASS=$(( PASS + 1 ))
    sleep 2
done

log "══════════════════════════════════════════"
log "Done. Passed=${PASS} Failed=${FAIL}"
log "Results: ${OUT_CSV}"
log "Run: python3 ${SCRIPT_DIR}/analyze.py ${OUT_CSV}"

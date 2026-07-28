#!/usr/bin/env bash
# run_precision_measurement.sh — 내부 시험: edgecore precision stage decomposition
# Measures T0~T6 pipeline with nanosecond precision using edgecore --v=4 logs.
#
# Usage: bash run_precision_measurement.sh [N=20]

set -euo pipefail

N="${1:-20}"
NAMESPACE="default"
NODE="gpu-node-01"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RESULTS_DIR="${SCRIPT_DIR}/results/exp3"
WARMUP=3
OUT_CSV="${RESULTS_DIR}/precision_results.csv"

mkdir -p "${RESULTS_DIR}"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%S)Z] $*"; }
err() { echo "[ERROR] $*" >&2; }

# ── Wait for pod phase ───────────────────────────────────────────────────────
wait_pod_phase() {
    local pod="$1" phase="$2" timeout="${3:-300}"
    local deadline=$(( $(date +%s) + timeout ))
    while true; do
        local cur
        cur=$(kubectl get pod "${pod}" -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        [[ "${cur}" == "${phase}" ]] && return 0
        [[ "${cur}" == "Failed" ]] && { err "Pod ${pod} Failed"; return 1; }
        (( $(date +%s) >= deadline )) && { err "Timeout waiting ${pod}=${phase}"; return 1; }
        sleep 0.3
    done
}

# ── Wait for tag in pod logs, returns value ──────────────────────────────────
wait_log_ns() {
    local pod="$1" container="$2" tag="$3" timeout="${4:-120}"
    local deadline=$(( $(date +%s) + timeout ))
    while true; do
        local val raw
        raw=$(kubectl logs "${pod}" -c "${container}" -n "${NAMESPACE}" 2>/dev/null || true)
        val=$(echo "${raw}" | grep -m1 "^\[${tag}\]" | awk '{print $2}' || true)
        if [[ -n "${val}" ]]; then echo "${val}"; return 0; fi
        if (( $(date +%s) >= deadline )); then echo "N/A"; return 0; fi
        sleep 0.3
    done
}

# ── Cleanup ──────────────────────────────────────────────────────────────────
cleanup_pod() {
    kubectl delete pod "$1" -n "${NAMESPACE}" --ignore-not-found --wait=false 2>/dev/null || true
}

# ── Setup: ConfigMap ─────────────────────────────────────────────────────────
log "Creating ConfigMap gpu-precision-scripts..."
kubectl create configmap gpu-precision-scripts \
    --from-file=inference_script_v3.py="${SCRIPT_DIR}/inference_script_v3.py" \
    --from-file=exit_watcher.py="${SCRIPT_DIR}/exit_watcher.py" \
    -n "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
log "ConfigMap ready."

# ── Start edgecore JSON log collector ────────────────────────────────────────
log "Starting edgecore JSON log collector..."
kubectl apply -f "${SCRIPT_DIR}/edgecore_collector_json.yaml" -n "${NAMESPACE}"
for i in $(seq 1 30); do
    STATUS=$(kubectl get pod edgecore-json-collector -n "${NAMESPACE}" \
             -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    [[ "${STATUS}" == "Running" ]] && break
    sleep 2
done
STATUS=$(kubectl get pod edgecore-json-collector -n "${NAMESPACE}" \
         -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
if [[ "${STATUS}" != "Running" ]]; then
    err "edgecore-json-collector not Running (phase=${STATUS}). edgecore logs may be unavailable."
fi
log "edgecore-json-collector phase=${STATUS}"

# CSV header
cat > "${OUT_CSV}" <<'HDR'
iteration,warmup,t0_ns,t1_ns,t_container_finished_ms,t0_to_t1_ms,t2_pleg_ms,t3_sandbox_ms,t4_device_ms,t5_podstatus_ms,t6_nodestatus_ms,t0_to_t2_ms,t0_to_t3_ms,t0_to_t4_ms,t0_to_t5_ms,t0_to_t6_ms,pod_uid
HDR

PASS=0; FAIL=0

for i in $(seq 1 "${N}"); do
    ITER=$(printf "%03d" "${i}")
    POD="gpu-precision-${ITER}"
    IS_WARMUP=$(( i <= WARMUP ? 1 : 0 ))
    ITER_DIR="${RESULTS_DIR}/iter_${ITER}"
    mkdir -p "${ITER_DIR}"

    log "══════════════════════════════════════════"
    log "Iteration ${i}/${N}  warmup=${IS_WARMUP}"
    log "══════════════════════════════════════════"

    cleanup_pod "${POD}" 2>/dev/null || true

    # Mark start time for edgecore log window
    T_START_NS=$(date +%s%N)

    # Apply pod
    sed "s/__ITER__/${ITER}/g" "${SCRIPT_DIR}/pod_precision_template.yaml" \
        | kubectl apply -n "${NAMESPACE}" -f -
    log "Pod ${POD} submitted at $(date -u +%T.%3N)"

    # Wait for T0 from main container
    T0_NS=$(wait_log_ns "${POD}" "main" "T0" 180)
    log "T0 = ${T0_NS} ns"

    if [[ "${T0_NS}" == "N/A" ]]; then
        err "T0 not found for iter ${i}, skipping"
        cleanup_pod "${POD}"
        FAIL=$(( FAIL + 1 ))
        continue
    fi

    # Wait for T1 from watcher container (up to 5s after T0)
    T1_NS=$(wait_log_ns "${POD}" "watcher" "T1" 15)
    log "T1 = ${T1_NS} ns"

    # Wait pod Succeeded
    wait_pod_phase "${POD}" "Succeeded" 60 || {
        err "Pod ${POD} did not Succeed, skipping"
        cleanup_pod "${POD}"
        FAIL=$(( FAIL + 1 ))
        continue
    }

    # Collect pod status
    kubectl get pod "${POD}" -n "${NAMESPACE}" -o json > "${ITER_DIR}/pod_status.json" 2>/dev/null || true
    kubectl logs "${POD}" -c main -n "${NAMESPACE}" > "${ITER_DIR}/main.log" 2>/dev/null || true
    kubectl logs "${POD}" -c watcher -n "${NAMESPACE}" > "${ITER_DIR}/sidecar.log" 2>/dev/null || true

    # T_container_finished from K8s API
    T_FIN_ISO=$(kubectl get pod "${POD}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.containerStatuses[?(@.name=="main")].state.terminated.finishedAt}' \
        2>/dev/null || echo "N/A")
    [[ -z "${T_FIN_ISO}" ]] && T_FIN_ISO="N/A"

    # Pod UID
    POD_UID=$(kubectl get pod "${POD}" -n "${NAMESPACE}" \
        -o jsonpath='{.metadata.uid}' 2>/dev/null || echo "N/A")

    # Snapshot edgecore JSON logs from collector (everything since T_START)
    kubectl logs edgecore-json-collector -n "${NAMESPACE}" 2>/dev/null \
        > "${ITER_DIR}/edgecore.jsonl" || true
    log "edgecore log lines: $(wc -l < "${ITER_DIR}/edgecore.jsonl")"

    # Compute deltas with Python
    DELTAS=$(python3 - "${ITER_DIR}/edgecore.jsonl" "${T0_NS}" "${POD_UID}" "${POD}" <<'PYEOF'
import sys, json

jsonl_path = sys.argv[1]
t0_ns = int(sys.argv[2]) if sys.argv[2] != "N/A" else None
pod_uid = sys.argv[3]
pod_name = sys.argv[4]

# Stage keyword patterns (pod-filtered: message must mention pod_uid or pod_name)
POD_STAGE_KEYWORDS = {
    # T2: PLEG detects container exit — generic.go:184 "GenericPLEG" contains podUID
    'T2': ['PLEG', 'GenericPLEG', 'container died', 'ContainerDied', 'pleg',
           'container finished'],
    # T3: Sandbox/container teardown — kubelet.go:1884 "SyncTerminatingPod enter"
    'T3': ['SyncTerminatingPod', 'Killing', 'killing container',
           'StopPodSandbox', 'stop pod sandbox'],
    # T5: Pod status patched to Succeeded — status_manager.go:874 "Patch status for pod"
    'T5': ['Patch status for pod', 'Status for pod updated',
           'SyncTerminatedPod', 'phase=Succeeded', 'SyncPodStatus'],
}

# Stage keyword patterns (NOT pod-filtered: device/node messages lack pod references)
GLOBAL_STAGE_KEYWORDS = {
    # T4: GPU device manager reclaims GPU — manager.go:279 "Processed device updates"
    'T4': ['Processed device updates'],
    # T6: Node syncNodeStatus — interface.go:432 "Looking for default routes" or
    #     kubelet.go:2758 "Container runtime status" (part of syncNodeStatus cycle)
    'T6': ['Looking for default routes', 'Container runtime status',
           'Updating node status', 'Node status updated', 'PatchNodeStatus'],
}

results = {k: None for k in list(POD_STAGE_KEYWORDS) + list(GLOBAL_STAGE_KEYWORDS)}
t0_ms = t0_ns / 1e6 if t0_ns else None

# Parse JSON log
entries = []
try:
    with open(jsonl_path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
                msg_raw = obj.get('MESSAGE')
                msg = (msg_raw if isinstance(msg_raw, str) else '') or ''
                ts_us = int(obj.get('__REALTIME_TIMESTAMP', 0))
                ts_ms = ts_us / 1000.0  # microseconds → milliseconds
                entries.append((ts_ms, msg))
            except:
                continue
except FileNotFoundError:
    pass

# Pod-filtered stages: 500ms before T0 to catch fast events
pod_window_ms = t0_ms - 500 if t0_ms else 0
# Global stages (T4 device, T6 node): start exactly at T0 to avoid
# capturing cleanup from the previous iteration
global_window_ms = t0_ms if t0_ms else 0
uid_short = pod_uid[:8] if pod_uid and pod_uid != "N/A" else ""

for ts_ms, msg in entries:
    if ts_ms < pod_window_ms:
        continue
    msg_low = msg.lower()
    pod_match = (pod_uid in msg or pod_name in msg or
                 (uid_short and uid_short in msg))

    # Pod-filtered stages
    if pod_match and ts_ms >= pod_window_ms:
        for stage, kws in POD_STAGE_KEYWORDS.items():
            if results[stage] is None:
                for kw in kws:
                    if kw.lower() in msg_low:
                        results[stage] = ts_ms
                        break

    # Global stages (no pod filter — device/node messages lack pod references)
    # Use stricter window starting at T0 to avoid prev-iteration contamination
    if ts_ms >= global_window_ms:
        for stage, kws in GLOBAL_STAGE_KEYWORDS.items():
            if results[stage] is None:
                for kw in kws:
                    if kw.lower() in msg_low:
                        results[stage] = ts_ms
                        break

# Output: T2_ms T3_ms T4_ms T5_ms T6_ms (or N/A)
for k in ['T2', 'T3', 'T4', 'T5', 'T6']:
    v = results[k]
    print(f"{v:.3f}" if v is not None else "N/A", end=" ")
print()
PYEOF
    ) || DELTAS="N/A N/A N/A N/A N/A"

    read -r T2_MS T3_MS T4_MS T5_MS T6_MS <<< "${DELTAS}"

    # Compute ms values
    T0_MS=$(python3 -c "print(f'{int(\"${T0_NS}\")/1e6:.3f}')" 2>/dev/null || echo "N/A")
    T1_MS=$(python3 -c "print(f'{int(\"${T1_NS}\")/1e6:.3f}')" 2>/dev/null || echo "N/A")

    delta() {
        local a="$1" b="$2"
        [[ "$a" == "N/A" || "$b" == "N/A" ]] && echo "N/A" && return
        python3 -c "print(f'{($b - $a):.3f}')" 2>/dev/null || echo "N/A"
    }

    D_T0_T1=$(delta "${T0_MS}" "${T1_MS}")
    D_T0_T2=$(delta "${T0_MS}" "${T2_MS}")
    D_T0_T3=$(delta "${T0_MS}" "${T3_MS}")
    D_T0_T4=$(delta "${T0_MS}" "${T4_MS}")
    D_T0_T5=$(delta "${T0_MS}" "${T5_MS}")
    D_T0_T6=$(delta "${T0_MS}" "${T6_MS}")

    T_FIN_MS=$(python3 - "${T_FIN_ISO}" <<'PYEOF' 2>/dev/null || echo "N/A"
import sys, re, datetime
s = sys.argv[1] if len(sys.argv) > 1 else ""
if not s or s == "N/A":
    print("N/A"); sys.exit(0)
s = re.sub(r'Z$', '+00:00', s)
try:
    dt = datetime.datetime.fromisoformat(s)
except:
    print("N/A"); sys.exit(0)
if dt.tzinfo is None:
    dt = dt.replace(tzinfo=datetime.timezone.utc)
print(f"{dt.timestamp()*1000:.3f}")
PYEOF
    )

    log "  T0→T1=${D_T0_T1}ms  T0→T2=${D_T0_T2}ms  T0→T3=${D_T0_T3}ms"
    log "  T0→T4=${D_T0_T4}ms  T0→T5=${D_T0_T5}ms  T0→T6=${D_T0_T6}ms"

    # Write CSV row
    echo "${i},${IS_WARMUP},${T0_NS},${T1_NS},${T_FIN_MS},${D_T0_T1},${T2_MS},${T3_MS},${T4_MS},${T5_MS},${T6_MS},${D_T0_T2},${D_T0_T3},${D_T0_T4},${D_T0_T5},${D_T0_T6},${POD_UID}" \
        >> "${OUT_CSV}"

    cleanup_pod "${POD}"
    PASS=$(( PASS + 1 ))
    sleep 2
done

log "Stopping edgecore JSON collector..."
kubectl delete pod edgecore-json-collector -n "${NAMESPACE}" --ignore-not-found 2>/dev/null || true

log "══════════════════════════════════════════"
log "Done. Passed=${PASS} Failed=${FAIL}"
log "Results: ${OUT_CSV}"
log "Run: python3 ${SCRIPT_DIR}/analyze_precision.py ${OUT_CSV}"

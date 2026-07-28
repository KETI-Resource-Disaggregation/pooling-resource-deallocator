#!/usr/bin/env bash
# run_release_measurement.sh — 내부 시험: GPU resource release pipeline measurement
# Measures T0 (inference done) → T6 (node API update) with all sub-stages.
#
# Usage: bash run_release_measurement.sh [N=20]

set -euo pipefail

N="${1:-20}"
NAMESPACE="default"
NODE="gpu-node-01"
RESULTS_DIR="$(cd "$(dirname "$0")" && pwd)/results/exp2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WARMUP=3
OUT_CSV="${RESULTS_DIR}/release_results.csv"

mkdir -p "${RESULTS_DIR}"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%S)Z] $*"; }
err() { echo "[ERROR] $*" >&2; }

# ── ns string → ms float ────────────────────────────────────────────────────
ns_to_ms() {
    python3 -c "v='$1'; print('N/A') if v=='N/A' else print(f'{int(v)/1e6:.3f}')" 2>/dev/null || echo "N/A"
}

# ── epoch-ms subtraction ────────────────────────────────────────────────────
delta_ms() {
    local a="$1" b="$2"
    [[ "$a" == "N/A" || "$b" == "N/A" ]] && echo "N/A" && return
    python3 -c "print(f'{($b - $a):.3f}')" 2>/dev/null || echo "N/A"
}

# ── ISO8601 → epoch ms ──────────────────────────────────────────────────────
iso_to_ms() {
    python3 - "$1" <<'PYEOF'
import sys, re, datetime
s = sys.argv[1] if len(sys.argv) > 1 else ""
if not s or s == "N/A":
    print("N/A"); sys.exit(0)
s = re.sub(r'Z$', '+00:00', s)
s = re.sub(r'(\.\d{6})\d+', r'\1', s)
try:
    dt = datetime.datetime.fromisoformat(s)
except:
    print("N/A"); sys.exit(0)
if dt.tzinfo is None:
    dt = dt.replace(tzinfo=datetime.timezone.utc)
print(f"{dt.timestamp()*1000:.3f}")
PYEOF
}

# ── Poll pod for phase ───────────────────────────────────────────────────────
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

# ── Wait for a tag in pod logs, return ns value ─────────────────────────────
wait_log_ns() {
    local pod="$1" tag="$2" timeout="${3:-300}"
    local deadline=$(( $(date +%s) + timeout ))
    while true; do
        local val raw
        # Capture first, then grep — avoids SIGPIPE on kubectl when grep exits early
        raw=$(kubectl logs "${pod}" -n "${NAMESPACE}" 2>/dev/null || true)
        val=$(echo "${raw}" | grep -m1 "^\[${tag}\]" | awk '{print $2}' || true)
        if [[ -n "${val}" ]]; then echo "${val}"; return 0; fi
        local phase
        phase=$(kubectl get pod "${pod}" -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        if [[ "${phase}" == "Failed" ]]; then echo "N/A"; return 0; fi
        if (( $(date +%s) >= deadline )); then echo "N/A"; return 0; fi
        sleep 0.5
    done
}

# ── Get tag value from already-completed pod logs ───────────────────────────
get_log_ns() {
    local pod="$1" tag="$2"
    kubectl logs "${pod}" -n "${NAMESPACE}" 2>/dev/null \
        | grep -m1 "^\[${tag}\]" | awk '{print $2}' || echo "N/A"
}

# ── Extract edgecore T2/T3/T5 from collector logs ───────────────────────────
# Searches collector pod stdout for messages about a specific pod
extract_edgecore_ts() {
    local pod_name="$1" keyword="$2" since_ms="$3"
    # Get collector logs and grep for pod_name + keyword
    # since_ms: only return timestamps after this epoch-ms
    local raw
    raw=$(kubectl logs edgecore-log-collector -n "${NAMESPACE}" --tail=2000 2>/dev/null \
          | grep -i "${pod_name}" | grep -i "${keyword}" || echo "")
    if [[ -z "$raw" ]]; then echo "N/A"; return; fi
    # Extract first matching timestamp (format: "HH:MM:SS.ffffff")
    echo "$raw" | python3 - "$since_ms" <<'PYEOF' 2>/dev/null || echo "N/A"
import sys, re, datetime, calendar
lines = sys.stdin.read().strip().split('\n')
since_ms = float(sys.argv[1]) if len(sys.argv) > 1 else 0
# Parse "Apr 12 06:35:44.072195 ..." or "I0412 06:35:44.072183"
ts_pat = re.compile(r'(\w{3}\s+\d+\s+\d{2}:\d{2}:\d{2}\.\d+)')
year = datetime.datetime.utcnow().year
for line in lines:
    m = ts_pat.search(line)
    if not m: continue
    try:
        dt = datetime.datetime.strptime(f"{year} {m.group(1)}", "%Y %b %d %H:%M:%S.%f")
        dt = dt.replace(tzinfo=datetime.timezone.utc)
        ms = dt.timestamp() * 1000
        if ms > since_ms:
            print(f"{ms:.3f}")
            sys.exit(0)
    except: continue
print("N/A")
PYEOF
}

# ── Node watch: returns first MODIFIED event timestamp after since_ms ────────
get_node_watch_ts() {
    local watch_file="$1" since_ms="$2"
    [[ ! -f "$watch_file" ]] && echo "N/A" && return
    python3 - "$watch_file" "$since_ms" <<'PYEOF' 2>/dev/null || echo "N/A"
import sys, json
watch_file = sys.argv[1]
since_ms = float(sys.argv[2]) if len(sys.argv) > 2 else 0
with open(watch_file) as f:
    for line in f:
        line = line.strip()
        if not line: continue
        parts = line.split(' ', 1)
        if len(parts) < 2: continue
        try:
            ts_ms = float(parts[0])
        except: continue
        if ts_ms <= since_ms: continue
        try:
            obj = json.loads(parts[1])
            if obj.get('type') == 'MODIFIED':
                print(f"{ts_ms:.3f}")
                sys.exit(0)
        except: continue
print("N/A")
PYEOF
}

# ── Cleanup ──────────────────────────────────────────────────────────────────
cleanup_pod() {
    local name="$1"
    kubectl delete pod "${name}" -n "${NAMESPACE}" --ignore-not-found --wait=false 2>/dev/null || true
}

# ── Setup: ConfigMap + collector pod ────────────────────────────────────────

log "Creating ConfigMap gpu-release-scripts..."
kubectl create configmap gpu-release-scripts \
    --from-file=inference_script_v2.py="${SCRIPT_DIR}/inference_script_v2.py" \
    -n "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
log "ConfigMap ready."

log "Starting edgecore log collector pod..."
kubectl apply -f "${SCRIPT_DIR}/edgecore_collector.yaml" -n "${NAMESPACE}"
for i in $(seq 1 30); do
    STATUS=$(kubectl get pod edgecore-log-collector -n "${NAMESPACE}" \
             -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    [[ "${STATUS}" == "Running" ]] && break
    sleep 2
done
STATUS=$(kubectl get pod edgecore-log-collector -n "${NAMESPACE}" \
         -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
[[ "${STATUS}" != "Running" ]] && err "edgecore-log-collector not Running (phase=${STATUS})."
log "Collector phase=${STATUS}"

# Background node heartbeat monitor (every 5s, used to derive T6 post-hoc)
HB_LOG="${RESULTS_DIR}/node_heartbeat.log"
(while true; do
    HB=$(kubectl get node "${NODE}" \
         -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastHeartbeatTime}' \
         2>/dev/null || echo "")
    echo "$(date +%s%3N) ${HB}" >> "${HB_LOG}"
    sleep 5
done) &
HB_PID=$!
log "Node heartbeat monitor started (PID=${HB_PID})"

# CSV header
cat > "${OUT_CSV}" <<'HDR'
iteration,warmup,t0_ns,t1_ns,t_container_finished_ms,t_pod_succeeded_ms,t6_node_watch_ms,t0_to_t1_ms,t0_to_container_finished_ms,t0_to_pod_succeeded_ms,t0_to_t6_ms,t_container_finished_to_t6_ms
HDR

# ── Main loop ────────────────────────────────────────────────────────────────
PASS=0; FAIL=0

for i in $(seq 1 "${N}"); do
    ITER=$(printf "%03d" "${i}")
    POD="gpu-release-${ITER}"
    IS_WARMUP=$(( i <= WARMUP ? 1 : 0 ))
    ITER_DIR="${RESULTS_DIR}/iter_${ITER}"
    mkdir -p "${ITER_DIR}"

    log "══════════════════════════════════════════"
    log "Iteration ${i}/${N}  warmup=${IS_WARMUP}"
    log "══════════════════════════════════════════"

    cleanup_pod "${POD}" 2>/dev/null || true

    WATCH_FILE="${ITER_DIR}/node_watch.log"

    # Apply pod
    T_APPLY=$(date +%s%3N)
    sed "s/__ITER__/${ITER}/g" "${SCRIPT_DIR}/pod_release_template.yaml" \
        | kubectl apply -n "${NAMESPACE}" -f -
    log "Pod ${POD} submitted at $(date -u +%T.%3N)"

    # Wait for T0 in pod logs
    T0_NS=$(wait_log_ns "${POD}" "T0" 300)
    log "T0 (inference done)  = ${T0_NS} ns"

    # Wait for pod to succeed
    wait_pod_phase "${POD}" "Succeeded" 120 || {
        err "Pod ${POD} failed at iter ${i}, skipping"
        cleanup_pod "${POD}"
        FAIL=$(( FAIL + 1 ))
        continue
    }

    # T6: look up first heartbeat change after T0 from the background HB log (post-hoc)
    T6_MS="N/A"

    # ── Collect timestamps ───────────────────────────────────────────────────

    T1_NS=$(get_log_ns "${POD}" "T1")

    T_CONTAINER_FINISHED_ISO=$(kubectl get pod "${POD}" -n "${NAMESPACE}" \
        -o jsonpath='{.status.containerStatuses[0].state.terminated.finishedAt}' \
        2>/dev/null || echo "N/A")
    [[ -z "${T_CONTAINER_FINISHED_ISO}" ]] && T_CONTAINER_FINISHED_ISO="N/A"

    T_POD_SUCCEEDED_ISO=$(kubectl get pod "${POD}" -n "${NAMESPACE}" \
        -o jsonpath="{.status.conditions[?(@.type=='Ready')].lastTransitionTime}" \
        2>/dev/null || echo "N/A")
    [[ -z "${T_POD_SUCCEEDED_ISO}" ]] && T_POD_SUCCEEDED_ISO="${T_CONTAINER_FINISHED_ISO}"

    # T0 in epoch-ms for node watch comparison
    T0_MS=$(python3 -c "print(f'{int(\"${T0_NS}\")/1e6:.3f}')" 2>/dev/null || echo "N/A")

    # T6 already captured via polling above (T6_MS variable)

    # Convert ISO to ms
    T_FIN_MS=$(iso_to_ms "${T_CONTAINER_FINISHED_ISO}")
    T_SUCC_MS=$(iso_to_ms "${T_POD_SUCCEEDED_ISO}")

    # T0 and T1 in ms
    T0_MS_CALC=$(python3 -c "print(f'{int(\"${T0_NS}\")/1e6:.3f}')" 2>/dev/null || echo "N/A")
    T1_MS_CALC=$(python3 -c "print(f'{int(\"${T1_NS}\")/1e6:.3f}')" 2>/dev/null || echo "N/A")
    # Persist T0 epoch-ms for post-hoc T6 lookup
    echo "${T0_MS_CALC}" > "${WATCH_FILE}"

    # Deltas
    D_T0_T1=$(delta_ms "${T0_MS_CALC}" "${T1_MS_CALC}")
    D_T0_FIN=$(delta_ms "${T0_MS_CALC}" "${T_FIN_MS}")
    D_T0_SUCC=$(delta_ms "${T0_MS_CALC}" "${T_SUCC_MS}")
    D_T0_T6=$(delta_ms "${T0_MS_CALC}" "${T6_MS}")
    D_FIN_T6=$(delta_ms "${T_FIN_MS}" "${T6_MS}")

    log "  T0=${T0_NS}ns  T1=${T1_NS}ns  T0→T1=${D_T0_T1}ms"
    log "  container_finished=${T_CONTAINER_FINISHED_ISO}  T0→finished=${D_T0_FIN}ms"
    log "  T6_node_watch=${T6_MS}ms  T0→T6=${D_T0_T6}ms"

    # Save pod status and logs
    kubectl get pod "${POD}" -n "${NAMESPACE}" -o json > "${ITER_DIR}/pod_status.json" 2>/dev/null || true
    kubectl logs "${POD}" -n "${NAMESPACE}" > "${ITER_DIR}/pod_logs.txt" 2>/dev/null || true

    # Save keti-gpu-plugin log window for T4 search (post-hoc)
    kubectl logs <gpu-plugin-pod> -n <plugin-namespace> --tail=100 \
        > "${ITER_DIR}/keti_gpu_plugin.log" 2>/dev/null || true

    # Write CSV row
    echo "${i},${IS_WARMUP},${T0_NS},${T1_NS},${T_FIN_MS},${T_SUCC_MS},${T6_MS},${D_T0_T1},${D_T0_FIN},${D_T0_SUCC},${D_T0_T6},${D_FIN_T6}" \
        >> "${OUT_CSV}"

    cleanup_pod "${POD}"
    PASS=$(( PASS + 1 ))
    sleep 2
done

log "Stopping heartbeat monitor and edgecore collector..."
kill "${HB_PID}" 2>/dev/null || true
kubectl delete pod edgecore-log-collector -n "${NAMESPACE}" --ignore-not-found 2>/dev/null || true

# Post-hoc T6: update CSV rows using heartbeat change log
log "Computing T6 from heartbeat log..."
python3 - "${RESULTS_DIR}" "${HB_LOG}" "${OUT_CSV}" <<'PYEOF'
import sys, csv, os, datetime

results_dir, hb_log, csv_path = sys.argv[1], sys.argv[2], sys.argv[3]

# Parse: "epoch_ms ISO\n", collect lines where ISO changed
hb_changes = []
try:
    prev = None
    with open(hb_log) as f:
        for line in f:
            p = line.strip().split(' ', 1)
            if len(p) < 2: continue
            try:
                wall_ms = float(p[0]); iso = p[1].strip()
                if prev is not None and iso != prev:
                    hb_changes.append((wall_ms, iso))
                prev = iso
            except: pass
except FileNotFoundError:
    print(f"HB log not found: {hb_log}"); sys.exit(0)

print(f"Heartbeat changes: {len(hb_changes)}")
for w, h in hb_changes:
    print(f"  wall={w:.0f}ms  hb={h}")

rows = []
with open(csv_path, newline='') as f:
    reader = csv.DictReader(f)
    fieldnames = reader.fieldnames
    for row in reader:
        rows.append(row)

updated = 0
for row in rows:
    idir = os.path.join(results_dir, f"iter_{int(row['iteration']):03d}")
    t0_file = os.path.join(idir, "node_watch.log")
    try:
        t0_ms = float(open(t0_file).read().strip())
    except: continue
    for wall_ms, iso in hb_changes:
        if wall_ms > t0_ms:
            t0_ns_ms = float(row.get('t0_ns', 0)) / 1e6
            row['t6_node_watch_ms'] = f"{wall_ms:.3f}"
            row['t0_to_t6_ms'] = f"{wall_ms - t0_ns_ms:.3f}"
            tfin = row.get('t_container_finished_ms', 'N/A')
            row['t_container_finished_to_t6_ms'] = 'N/A' if tfin == 'N/A' else f"{wall_ms - float(tfin):.3f}"
            updated += 1
            break

with open(csv_path, 'w', newline='') as f:
    writer = csv.DictWriter(f, fieldnames=fieldnames)
    writer.writeheader()
    writer.writerows(rows)
print(f"Updated T6 for {updated}/{len(rows)} rows.")
PYEOF

log "══════════════════════════════════════════"
log "Done. Passed=${PASS} Failed=${FAIL}"
log "Results: ${OUT_CSV}"
log "Run: python3 ${SCRIPT_DIR}/analyze_pipeline.py ${OUT_CSV}"

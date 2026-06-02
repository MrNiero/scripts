#!/bin/bash
# =============================================================================
# adguard-watchdog.sh
# Monitors all LXCs with "AdGuard" in their name on Proxmox.
# If CPU usage exceeds THRESHOLD% for ALERT_DURATION seconds, the container
# is forcefully stopped and restarted after RESTART_DELAY seconds.
# CPU is measured via cgroup v2 real-time delta sampling (same as Proxmox UI).
# =============================================================================

# --- Configuration ---
THRESHOLD=20            # CPU % that triggers the watchdog
POLL_INTERVAL=30        # Seconds between each CPU check
ALERT_DURATION=60       # Sustained seconds above threshold before action (2 min)
RESTART_DELAY=5         # Seconds to wait between stop and start
CGROUP_SAMPLE_SECS=2    # Duration of cgroup CPU sample window (keep ≤ POLL_INTERVAL)
LOG_FILE="/var/log/adguard-watchdog.log"

# Derived: how many consecutive "hot" polls before we act
ALERT_POLLS=$(( ALERT_DURATION / POLL_INTERVAL ))

# --- Helpers ---
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

# Get all VMID+name pairs where name contains "AdGuard" (case-insensitive)
get_adguard_ctids() {
    pct list 2>/dev/null \
        | awk 'NR>1 { vmid=$1; status=$2; $1=""; $2=""; name=$0; gsub(/^ +/,"",name); print vmid, status, name }' \
        | grep -i "adguard"
}

# Return current CPU % for a running LXC.
# Uses cgroup v2 real-time delta sampling: reads usage_usec twice over
# CGROUP_SAMPLE_SECS and computes utilisation against allocated vCPUs.
# This is the same method Proxmox uses internally for its UI graphs.
get_cpu_percent() {
    local vmid="$1"
    local cgroup_path="/sys/fs/cgroup/lxc/${vmid}/cpu.stat"

    if [[ ! -f "$cgroup_path" ]]; then
        log "WARN    | VMID=${vmid} — cgroup v2 path not found: ${cgroup_path}"
        echo "0"
        return
    fi

    # Get number of vCPUs assigned to this container
    local vcpus
    vcpus=$(pvesh get "/nodes/localhost/lxc/${vmid}/config" --output-format json 2>/dev/null \
            | python3 -c "import sys,json; d=json.load(sys.stdin); print(int(d.get('cores', d.get('cpulimit', 1))))" 2>/dev/null)
    vcpus=${vcpus:-1}
    [[ "$vcpus" -le 0 ]] && vcpus=1

    # Sample 1: wall time (ns) + CPU usage (usec)
    local t1 u1
    t1=$(date +%s%N)
    u1=$(awk '/^usage_usec/{print $2}' "$cgroup_path")

    sleep "$CGROUP_SAMPLE_SECS"

    # Sample 2
    local t2 u2
    t2=$(date +%s%N)
    u2=$(awk '/^usage_usec/{print $2}' "$cgroup_path")

    # cpu% = (cpu_usec_delta / wall_usec_delta / vcpus) * 100
    local cpu_pct
    cpu_pct=$(python3 -c "
used = $u2 - $u1
wall = ($t2 - $t1) / 1000
if wall <= 0:
    print(0)
else:
    print(int((used / wall / $vcpus) * 100))
" 2>/dev/null)

    echo "${cpu_pct:-0}"
}

# Force-stop then restart a container
bounce_container() {
    local vmid="$1"
    local name="$2"
    log "ACTION  | VMID=${vmid} (${name}) — forcing shutdown"
    pct stop "$vmid" --skiplock 1 2>&1 | tee -a "$LOG_FILE"
    log "WAIT    | VMID=${vmid} — sleeping ${RESTART_DELAY}s before restart"
    sleep "$RESTART_DELAY"
    log "ACTION  | VMID=${vmid} (${name}) — starting container"
    pct start "$vmid" 2>&1 | tee -a "$LOG_FILE"
    log "DONE    | VMID=${vmid} (${name}) — container restarted successfully"
}

# --- Main Loop ---
log "======================================================="
log "START   | AdGuard Watchdog initialised"
log "CONFIG  | threshold=${THRESHOLD}% | poll=${POLL_INTERVAL}s | window=${ALERT_DURATION}s (${ALERT_POLLS} polls)"
log "======================================================="

# Associative array: vmid -> consecutive hot-poll count
declare -A hot_count

while true; do
    # Discover AdGuard containers on every cycle (handles adds/removes)
    while IFS= read -r line; do
        vmid=$(echo "$line" | awk '{print $1}')
        status=$(echo "$line" | awk '{print $2}')
        name=$(echo "$line" | awk '{$1=$2=""; sub(/^ +/,""); print}')

        # Only watch running containers
        if [[ "$status" != "running" ]]; then
            log "SKIP    | VMID=${vmid} (${name}) — status=${status}"
            hot_count[$vmid]=0
            continue
        fi

        cpu=$(get_cpu_percent "$vmid")
        log "POLL    | VMID=${vmid} (${name}) — CPU=${cpu}% (hot_streak=${hot_count[$vmid]:-0}/${ALERT_POLLS})"

        if (( cpu > THRESHOLD )); then
            hot_count[$vmid]=$(( ${hot_count[$vmid]:-0} + 1 ))
            log "WARN    | VMID=${vmid} (${name}) — above threshold (${cpu}% > ${THRESHOLD}%) | streak=${hot_count[$vmid]}/${ALERT_POLLS}"

            if (( hot_count[$vmid] >= ALERT_POLLS )); then
                log "ALERT   | VMID=${vmid} (${name}) — sustained high CPU for ~${ALERT_DURATION}s — bouncing container!"
                bounce_container "$vmid" "$name"
                hot_count[$vmid]=0
            fi
        else
            if (( ${hot_count[$vmid]:-0} > 0 )); then
                log "CLEAR   | VMID=${vmid} (${name}) — CPU normalised, resetting streak"
            fi
            hot_count[$vmid]=0
        fi

    done < <(get_adguard_ctids)

    sleep "$(( POLL_INTERVAL - CGROUP_SAMPLE_SECS ))"
done

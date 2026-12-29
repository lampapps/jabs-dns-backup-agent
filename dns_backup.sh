#!/usr/bin/env bash
# =============================================================================
# dns_backup.sh
# Creates a compressed full SD card image of each HA DNS node via SSH.
#
# For each node in turn:
#   1. Stop services (keepalived first → VIP fails over to the peer node)
#   2. Wait for the peer to claim the VIP
#   3. Stream dd | gzip over SSH writing the image to the NAS
#   4. Restart services and wait for the node to fully rejoin
#   5. Repeat for the other node
#
# Run from your WORKSTATION (not on the RPi), as root by cron. Requires SSH key-based
# authentication and a narrow passwordless sudo rule on each node (see --print-sudoers).
#
# Usage:
#   ./dns_backup.sh [--dry-run] [--check] [--print-sudoers] [--test-email] [--help]
#
# Config file (sourced if present, in the same directory as this script):
#   dns_backup.conf
# Secrets (dashboard URL and key, SMTP login) are read from .env next to it, never from the conf.
#
#   python3      — only required if JABS_DASHBOARD_URL or EMAIL_SMTP_SERVER is
#                  set (see below). Used to run jabs_client.py, which reports
#                  imaging activity to a JABS dashboard's Agent Monitoring API,
#                  and emailer.py, which sends failure alert emails.
#                  Debian/Ubuntu : sudo apt install python3
#                  RHEL/Fedora   : sudo dnf install python3
#
# Cron example (weekly, Tuesdays at 01:00, on your workstation); deploy/install.sh writes it for you:
#   0 1 * * 2 root /usr/local/bin/jabs-dns-backup run
# =============================================================================

set -uo pipefail

# -----------------------------------------------------------------------------
# CONFIGURATION — defaults; override in dns_backup.conf or environment
# -----------------------------------------------------------------------------
DNS1_HOST="${DNS1_HOST:-dns1}"        # hostname or IP of first node
DNS2_HOST="${DNS2_HOST:-dns2}"        # hostname or IP of second node
# Every node to image, space-separated, in imaging order. Default: DNS1_HOST and DNS2_HOST. The nodes are reported
# to the dashboard as the targets DNS1, DNS2, ... by position, so only append new nodes; never reorder.
NODES="${NODES:-}"
SSH_USER="${SSH_USER:-pi}"            # SSH login user on each node
# Private key used for the nodes, and the file that pins their host keys (both made by `jabs-dns-backup setup`).
# The key is used only when it exists; the host keys are always checked strictly.
SSH_KEY="${SSH_KEY:-}"
KNOWN_HOSTS_FILE="${KNOWN_HOSTS_FILE:-}"

# Built-in SD card block device on RPi4
SD_DEVICE="${SD_DEVICE:-/dev/mmcblk0}"

# Space-separated list of services to stop before imaging, IN STOP ORDER.
# keepalived MUST be first so the VIP immediately fails over to the peer.
# They are restarted in reverse order after imaging.
STOP_SERVICES="${STOP_SERVICES:-keepalived dns caddy}"

# Seconds to wait after stopping keepalived before starting the image.
# Gives the peer node time to claim the VIP.
FAILOVER_WAIT="${FAILOVER_WAIT:-20}"

# Seconds to wait after restarting services on a node before imaging the peer.
# Gives the restarted node time to reclaim the VIP and fully rejoin.
REJOIN_WAIT="${REJOIN_WAIT:-30}"

# Before a node is stopped, at least one other node must be serving: every STOP_SERVICES unit active and, when
# DNS_CHECK_NAME is set, answering that name (needs `dig`). It is retried for up to PEER_WAIT_SECONDS.
DNS_CHECK_NAME="${DNS_CHECK_NAME:-}"
PEER_WAIT_SECONDS="${PEER_WAIT_SECONDS:-120}"

# After each image: read it back (gzip) and compare its size with the card's, then write <image>.sha256.
VERIFY_IMAGE="${VERIFY_IMAGE:-true}"

# Before each image, flush the node's card and remount it read-only (through the helper `setup` installs), and
# remount it read-write after. A card copied while mounted read-write is only crash-consistent; false skips this.
QUIESCE_NODE="${QUIESCE_NODE:-true}"
# NAS mount point — must be mounted and writable on this workstation
NAS_MOUNT="${NAS_MOUNT:-/mnt/nas-unas}"
BACKUP_BASE_DIR="${BACKUP_BASE_DIR:-${NAS_MOUNT}/backups}"

# Days to keep old image files per node (0 = no age limit)
IMAGE_RETENTION_DAYS="${IMAGE_RETENTION_DAYS:-90}"
# Never delete the newest N images of a node, however old, so a run of failed backups cannot empty the folder.
IMAGE_KEEP_MIN="${IMAGE_KEEP_MIN:-2}"
# Keep at most the newest N images of a node (0 = no count limit)
IMAGE_KEEP_COUNT="${IMAGE_KEEP_COUNT:-0}"
# Refuse to start when the NAS has less free space than this (GB; 0 = do not check)
MIN_FREE_GB="${MIN_FREE_GB:-10}"

# -----------------------------------------------------------------------------
# Load config file (must be owner-readable only — may contain SSH details)
# -----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly CONFIG_FILE="${SCRIPT_DIR}/dns_backup.conf"
readonly STATE_DIR="${SCRIPT_DIR}/state"

# Reported to the JABS dashboard as this agent's version; the number lives in the VERSION file next to this script.
SCRIPT_VERSION="$(tr -d '[:space:]' < "${SCRIPT_DIR}/VERSION" 2>/dev/null || true)"
if ! [[ "$SCRIPT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "WARN: VERSION file missing or malformed; reporting version 'unknown'" >&2
    SCRIPT_VERSION="unknown"
fi
readonly SCRIPT_VERSION

# ── Startup file-permission checks (run before dns_backup.conf is sourced, since sourcing runs its code) ──
JABS_CLIENT="${SCRIPT_DIR}/jabs_client.py"
readonly ENV_FILE="${SCRIPT_DIR}/.env"

# _mode_bits_set FILE MASK  →  succeeds when FILE has any permission bit of the octal MASK (e.g. 022) set.
_mode_bits_set() {
    local mode
    mode="$(stat -L -c '%a' "$1" 2>/dev/null)" || return 1
    [[ "$mode" =~ ^[0-7]+$ ]] || return 1
    (( (8#$mode & 8#$2) != 0 ))
}

# _owned_by_me FILE  →  succeeds when the current user owns FILE.
_owned_by_me() {
    [[ "$(stat -L -c '%u' "$1" 2>/dev/null)" == "$(id -u)" ]]
}

# Warnings found before logging exists; main() copies them into the log file.
STARTUP_WARNINGS=()
CONFIG_UNSAFE_REASON=""

# startup_security_checks  →  warns (stderr, and later the log) about loose permissions on .env and the conf, and
# sets CONFIG_UNSAFE_REASON when the conf must not be sourced (not ours, or writable by group/others).
startup_security_checks() {
    local msg
    if [[ -f "$ENV_FILE" ]]; then
        if _mode_bits_set "$ENV_FILE" 022; then
            STARTUP_WARNINGS+=("${ENV_FILE} is group- or world-writable; run: chmod 600 ${ENV_FILE}")
        fi
        if _mode_bits_set "$ENV_FILE" 044; then
            STARTUP_WARNINGS+=("${ENV_FILE} is group- or world-readable and holds secrets; run: chmod 600 ${ENV_FILE}")
        fi
    fi
    if [[ -f "$CONFIG_FILE" ]]; then
        if _mode_bits_set "$CONFIG_FILE" 022; then
            STARTUP_WARNINGS+=("${CONFIG_FILE} is group- or world-writable; run: chmod 600 ${CONFIG_FILE}")
            CONFIG_UNSAFE_REASON="it is group- or world-writable"
        fi
        if ! _owned_by_me "$CONFIG_FILE"; then
            CONFIG_UNSAFE_REASON="it is not owned by the current user"
        fi
    fi
    for msg in ${STARTUP_WARNINGS[@]+"${STARTUP_WARNINGS[@]}"}; do
        echo "WARN: ${msg}" >&2
    done
}

startup_security_checks

if [[ -f "$CONFIG_FILE" ]]; then
    if [[ -n "$CONFIG_UNSAFE_REASON" ]]; then
        echo "ERROR: refusing to source ${CONFIG_FILE}: ${CONFIG_UNSAFE_REASON}" >&2
        exit 1
    fi
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
fi

# ── JABS agent monitoring — defaults, so a config from before this feature
# existed still loads fine (JABS reporting simply stays disabled) ─────────

# dotenv_get KEY  →  prints KEY's value from .env (an optional `export`, surrounding quotes removed;
# the last one wins), or nothing. Parsed, never sourced, so .env cannot run code.
dotenv_get() {
    local key="$1" line k v value=""
    [[ -r "$ENV_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$line" || "$line" == \#* || "$line" != *=* ]] && continue
        line="${line#export }"
        k="${line%%=*}"; v="${line#*=}"
        k="${k#"${k%%[![:space:]]*}"}"; k="${k%"${k##*[![:space:]]}"}"
        v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
        if (( ${#v} >= 2 )) && [[ "${v:0:1}" == [\'\"] && "${v:0:1}" == "${v: -1}" ]]; then
            v="${v:1:${#v}-2}"
        fi
        [[ "$k" == "$key" ]] && value="$v"
    done < "$ENV_FILE"
    printf '%s' "$value"
}

# The dashboard URL and key are secrets, so only .env supplies them: a value in dns_backup.conf or the
# environment is ignored, and main() warns when the conf still has one.
JABS_SECRETS_IN_CONF=false
if [[ -f "$CONFIG_FILE" ]] \
        && grep -Eq '^[[:space:]]*(export[[:space:]]+)?(JABS_DASHBOARD_URL|JABS_SERVER_URL|JABS_AGENT_KEY)=' "$CONFIG_FILE"; then
    JABS_SECRETS_IN_CONF=true
fi
JABS_DASHBOARD_URL="$(dotenv_get JABS_DASHBOARD_URL)"
JABS_AGENT_KEY="$(dotenv_get JABS_AGENT_KEY)"
JABS_AGENT_VERSION="${SCRIPT_VERSION}"
: "${JABS_TIMEOUT:=10}"
# The machine this script runs on, reported with every request (the dashboard shows it beside the job).
: "${JABS_HOSTNAME:=${HOSTNAME:-}}"

# Single job name covering the entire run (both nodes); each node still
# reports its own host as the job target (target_id/target_label).
: "${JOB_NAME:=DNS Backup}"

# The job's identity on the dashboard (and the one history it keeps). JOB_NAME
# is only the display label. Unless dns_backup.conf sets JOB_ID, a UUID is
# generated on the first run and kept in state/job_id (see ensure_job_id).
JOB_ID="${JOB_ID:-}"
readonly JOB_ID_FILE="${STATE_DIR}/job_id"

# Optional: cron expression matching this script's crontab entry, reported
# to the dashboard for the "Next Event" column. Purely advisory — this
# script still only runs whenever cron actually invokes it.
: "${JOB_CRON:=}"

# Seconds between progress heartbeats sent while a node's dd/gzip pipeline
# is running (it can take a long time with no other natural checkpoint).
: "${JABS_PROGRESS_INTERVAL:=300}"

# Seconds between dd status=progress reports (local log + JABS POST) while
# imaging. Each report forks a python3 process; too short an interval causes
# enough concurrent fork/pipe churn alongside the ssh|gzip pipeline to
# occasionally surface transient "write error: Resource temporarily
# unavailable" EAGAIN errors on the script's own stdout.
: "${JABS_DD_PROGRESS_INTERVAL:=30}"

# ── Email alerts — independent of the JABS dashboard. Disabled unless both
# EMAIL_SMTP_SERVER and EMAIL_TO_ADDRS are set; SMTP credentials live in .env
# and are read by emailer.py itself ─────────────────────────────────────────
EMAILER="${SCRIPT_DIR}/emailer.py"
: "${EMAIL_SMTP_SERVER:=}"
: "${EMAIL_SMTP_PORT:=587}"
: "${EMAIL_USE_TLS:=true}"
: "${EMAIL_TO_ADDRS:=}"
: "${EMAIL_NOTIFY_ON_ERROR:=true}"
: "${EMAIL_NOTIFY_ON_SUCCESS:=false}"

# -----------------------------------------------------------------------------
# Derived runtime values (computed after config is sourced)
# -----------------------------------------------------------------------------
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# The nodes, in imaging order; node i is reported as DNS<i+1>. A host is never packed into a delimited string
# together with its id, so an IPv6 literal stays whole.
read -ra NODE_HOSTS <<< "${NODES:-${DNS1_HOST} ${DNS2_HOST}}"
: "${SSH_KEY:=${STATE_DIR}/ssh/id_ed25519}"
: "${KNOWN_HOSTS_FILE:=${STATE_DIR}/known_hosts}"
readonly LOCK_FILE="${STATE_DIR}/lock"
# The only commands the nodes' sudo rule allows (see print_sudoers); the script runs them by these exact paths.
readonly REMOTE_DD="/usr/bin/dd"
readonly REMOTE_SYSTEMCTL="/usr/bin/systemctl"
readonly REMOTE_QUIESCE="/usr/local/sbin/jabs-dns-quiesce"
readonly QUIESCE_HELPER="${SCRIPT_DIR}/node/jabs-dns-quiesce"

# Logs live locally next to the script (same style as the other JABS agents),
# not on the NAS alongside the images. Old logs are pruned in
# cleanup_old_images(), alongside their associated image files.
readonly LOG_DIR="${SCRIPT_DIR}/logs"
readonly LOG_FILE="${LOG_DIR}/sd_image_backup_${TIMESTAMP}.log"

DRY_RUN=false
TEST_EMAIL=false
CHECK_ONLY=false
PRINT_SUDOERS=false
ERRORS=0

# Reason for the most recent failure, included in alert emails.
LAST_ERROR=""

# True once an alert already covers this exit (or none is warranted), so the
# EXIT trap doesn't send a second, redundant one.
_EXIT_ALERT_DONE=false

# Trap state — tracks whether services on a node are currently stopped.
# The EXIT trap uses this to restart services if the script is interrupted.
_TRAP_NODE=""
_TRAP_SERVICES_STOPPED=false
# The services a stop was attempted for on that node (in stop order), so a partial stop restarts only those.
_STOPPED_SERVICES=()
# The node whose card was asked to go read-only and has not been put back read-write yet (empty: none), so the EXIT
# trap undoes it even when the script is interrupted.
_TRAP_QUIESCED=""

# In-flight job tracking, set by image_node() around each node's imaging
# run, cleared once that node's job is finalized. Lets the EXIT trap report
# the job as "stopped" on the JABS dashboard if the script is interrupted
# mid-image — otherwise it would stay stuck at status='running' forever.
CURRENT_RUN_ID=""
CURRENT_JOB_NAME=""
CURRENT_TARGET_ID=""
CURRENT_TARGET_LABEL=""
CURRENT_JOB_START_EPOCH=0

# Shared by both DNS1/DNS2 nodes in one script invocation (set once in
# main()) so the dashboard can group them into a single "job run" via
# --job-run-id.
JOB_RUN_ID=""

# PID of the background periodic-progress-heartbeat loop (see
# _start_progress_heartbeat/_stop_progress_heartbeat), if one is running.
JABS_PROGRESS_PID=""

# -----------------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------------
# _log_write LINE [FILE]  →  writes LINE+newline to stdout, or appends to FILE
# if given. The background progress heartbeat/watch_dd_progress loops
# (see below) forking python3 alongside the ssh|gzip imaging pipeline can
# transiently leave stdout non-blocking mid-write (a known bash/process-
# substitution interaction), causing "write error: Resource temporarily
# unavailable" (EAGAIN) instead of the normal blocking wait. A short retry
# loop absorbs that instead of silently dropping the log line and spamming
# bash's own write-error message.
_log_write() {
    local line="$1" file="${2:-}"
    local attempt
    for attempt in 1 2 3 4 5; do
        if [[ -n "$file" ]]; then
            printf '%s\n' "$line" >> "$file" 2>/dev/null && return 0
        else
            printf '%s\n' "$line" 2>/dev/null && return 0
        fi
        sleep 0.2
    done
    return 1
}

log() {
    local level="$1"; shift
    local ts line
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    printf -v line '[%s] [%-5s] %s' "$ts" "$level" "$*"
    _log_write "$line"
    if [[ -d "$(dirname "$LOG_FILE")" ]]; then
        _log_write "$line" "$LOG_FILE"
    fi
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

die() {
    log_error "$*"
    _EXIT_ALERT_DONE=true
    send_email_alert error "${JOB_NAME} aborted before imaging" "$*"
    exit 1
}

# -----------------------------------------------------------------------------
# SSH helper
# -----------------------------------------------------------------------------
# build_ssh_opts  →  fills SSH_OPTS: no prompts, host keys pinned in KNOWN_HOSTS_FILE (never trusted on first
# use), and the dedicated key when it exists.
build_ssh_opts() {
    SSH_OPTS=(-o ConnectTimeout=15 -o BatchMode=yes -o StrictHostKeyChecking=yes
        -o "UserKnownHostsFile=${KNOWN_HOSTS_FILE}")
    if [[ -r "${SSH_KEY}" ]]; then
        SSH_OPTS+=(-i "${SSH_KEY}" -o IdentitiesOnly=yes)
    fi
}

_ssh() {
    local host="$1"; shift
    ssh ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "${SSH_USER}@${host}" "$@"
}

# node_id INDEX  →  prints the node's id on the dashboard (INDEX counts from 0): DNS1, DNS2, ...
node_id() {
    printf 'DNS%s' "$(( $1 + 1 ))"
}

# node_host NODE  →  prints the host of DNS1, DNS2, ... (kept apart from the node id, so an IPv6 literal is safe).
node_host() {
    local n="${1#DNS}"
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s' "${NODE_HOSTS[n-1]:-}"
}

# validate_config  →  prints one line per problem in the settings and fails when there is any. Hosts, devices and
# service names end up in ssh and remote shell commands, so only plain characters are accepted.
validate_config() {
    local bad=0 name host svc seen=" "
    _bad() { echo "$1"; bad=1; }
    if (( ${#NODE_HOSTS[@]} < 2 )); then
        _bad "at least two nodes are needed (DNS1_HOST and DNS2_HOST, or NODES)"
    fi
    for host in ${NODE_HOSTS[@]+"${NODE_HOSTS[@]}"}; do
        [[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9._:%-]*$ ]] || _bad "node host '${host}' has unsupported characters"
        [[ "$seen" == *" ${host} "* ]] && _bad "node host '${host}' is listed twice"
        seen+="${host} "
    done
    [[ "$SSH_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || _bad "SSH_USER '${SSH_USER}' is not a plain user name"
    [[ "$SD_DEVICE" =~ ^/dev/[A-Za-z0-9/_-]+$ ]] || _bad "SD_DEVICE '${SD_DEVICE}' is not a /dev path of plain characters"
    for svc in $STOP_SERVICES; do
        [[ "$svc" =~ ^[A-Za-z0-9@._-]+$ ]] || _bad "service '${svc}' has unsupported characters"
    done
    [[ -n "${STOP_SERVICES// /}" ]] || _bad "STOP_SERVICES is empty"
    for name in FAILOVER_WAIT REJOIN_WAIT PEER_WAIT_SECONDS IMAGE_RETENTION_DAYS IMAGE_KEEP_MIN IMAGE_KEEP_COUNT \
            MIN_FREE_GB JABS_PROGRESS_INTERVAL JABS_DD_PROGRESS_INTERVAL; do
        [[ "${!name}" =~ ^[0-9]+$ ]] || _bad "${name} '${!name}' is not a whole number"
    done
    [[ "$VERIFY_IMAGE" == true || "$VERIFY_IMAGE" == false ]] || _bad "VERIFY_IMAGE must be true or false"
    [[ "$QUIESCE_NODE" == true || "$QUIESCE_NODE" == false ]] || _bad "QUIESCE_NODE must be true or false"
    [[ -z "$DNS_CHECK_NAME" || "$DNS_CHECK_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || _bad "DNS_CHECK_NAME has unsupported characters"
    [[ "$NAS_MOUNT" == /* && "$BACKUP_BASE_DIR" == /* ]] || _bad "NAS_MOUNT and BACKUP_BASE_DIR must be absolute paths"
    return "$bad"
}

# sudo_commands  →  prints the commands the nodes must allow without a password, one per line: reading the card,
# stopping and starting each service and, unless QUIESCE_NODE=false, the read-only helper. Nothing else is needed.
sudo_commands() {
    local svc
    echo "${REMOTE_DD} if=${SD_DEVICE} bs=4M"
    echo "${REMOTE_DD} if=${SD_DEVICE} bs=4M status=progress"
    for svc in $STOP_SERVICES; do
        echo "${REMOTE_SYSTEMCTL} stop ${svc}"
        echo "${REMOTE_SYSTEMCTL} start ${svc}"
    done
    if [[ "$QUIESCE_NODE" == true ]]; then
        echo "${REMOTE_QUIESCE} ro"
        echo "${REMOTE_QUIESCE} rw"
    fi
}

# print_sudoers  →  prints the sudoers.d file for the nodes. sudoers wants `=` escaped in command arguments.
print_sudoers() {
    local cmd first=true
    echo "# JABS DNS backup: image the SD card, stop or start the DNS services and flush the card read-only, nothing else."
    echo "Cmnd_Alias JABS_DNS_BACKUP = \\"
    while IFS= read -r cmd; do
        "$first" || echo ", \\"
        first=false
        printf '    %s' "${cmd//=/\\=}"
    done < <(sudo_commands)
    echo
    echo "${SSH_USER} ALL=(root) NOPASSWD: JABS_DNS_BACKUP"
}

# node_sudo_missing HOST  →  prints each required command the node would ask a password for; fails when any.
node_sudo_missing() {
    local host="$1" cmd rc=0
    while IFS= read -r cmd; do
        if ! _ssh "$host" "sudo -n -l ${cmd}" >/dev/null 2>&1; then
            echo "$cmd"
            rc=1
        fi
    done < <(sudo_commands)
    return "$rc"
}

# node_helper_state HOST  →  prints whether HOST has this agent's read-only helper: current, outdated (a different
# version is installed) or missing.
node_helper_state() {
    local host="$1" want have
    want="$(sha256sum < "$QUIESCE_HELPER" 2>/dev/null | cut -d' ' -f1)"
    have="$(_ssh "$host" "sha256sum < ${REMOTE_QUIESCE}" 2>/dev/null | cut -d' ' -f1)"
    if [[ -z "$have" ]]; then
        echo missing
    elif [[ "$have" == "$want" ]]; then
        echo current
    else
        echo outdated
    fi
}

# node_healthy HOST  →  succeeds when every STOP_SERVICES unit is active on HOST and, when DNS_CHECK_NAME is set
# and dig is installed, HOST answers that name.
node_healthy() {
    local host="$1"
    _ssh "$host" "for s in ${STOP_SERVICES}; do systemctl is-active --quiet \"\$s\" || exit 1; done" 2>/dev/null \
        || return 1
    if [[ -n "$DNS_CHECK_NAME" ]] && command -v dig &>/dev/null; then
        [[ -n "$(dig +short +time=3 +tries=1 "@${host}" "${DNS_CHECK_NAME}" 2>/dev/null)" ]] || return 1
    fi
    return 0
}

# wait_for_peer HOST  →  succeeds once any node other than HOST is healthy, retrying for PEER_WAIT_SECONDS: a node
# is only stopped while someone else can answer. A stopped peer (just restarted) gets time to rejoin.
wait_for_peer() {
    local self="$1" host waited=0
    if "$DRY_RUN"; then
        log_info "[DRY RUN] Would check that another node is serving before stopping ${self}"
        return 0
    fi
    while :; do
        for host in "${NODE_HOSTS[@]}"; do
            [[ "$host" == "$self" ]] && continue
            if node_healthy "$host"; then
                log_info "Peer ${host} is serving; safe to stop ${self}"
                return 0
            fi
        done
        (( waited >= PEER_WAIT_SECONDS )) && return 1
        sleep 10
        waited=$(( waited + 10 ))
    done
}

# acquire_lock  →  takes the run lock (kept until the script exits); fails when another run holds it.
acquire_lock() {
    ( umask 077; mkdir -p "${STATE_DIR}" ) 2>/dev/null || return 2
    exec 9>>"${LOCK_FILE}" || return 2
    flock -n 9
}

# -----------------------------------------------------------------------------
# Service control
# -----------------------------------------------------------------------------
stop_services() {
    local host="$1"
    # Convert space-separated string to array
    read -ra svcs <<< "$STOP_SERVICES"

    if "$DRY_RUN"; then
        log_info "[DRY RUN] Would stop on ${host}: ${STOP_SERVICES}"
        return 0
    fi

    log_info "Stopping services on ${host} (${STOP_SERVICES}) ..."
    # Armed before the first stop so the EXIT trap restarts a half-stopped node too.
    _TRAP_NODE="$host"
    _TRAP_SERVICES_STOPPED=true
    _STOPPED_SERVICES=()
    local svc
    for svc in "${svcs[@]}"; do
        _STOPPED_SERVICES+=( "$svc" )
        if _ssh "$host" "sudo -n ${REMOTE_SYSTEMCTL} stop ${svc}" 2>/dev/null; then
            log_info "  Stopped: ${svc}"
        else
            log_error "  Could not stop ${svc} on ${host}"
            _note_error "Could not stop ${svc} on ${host}; imaging aborted"
            return 1
        fi
    done
}

start_services() {
    local host="$1"
    # Restart in reverse stop order: whatever a stop was attempted for, else the whole list
    local svcs=()
    if (( ${#_STOPPED_SERVICES[@]} > 0 )); then
        svcs=( "${_STOPPED_SERVICES[@]}" )
    else
        read -ra svcs <<< "$STOP_SERVICES"
    fi
    local reversed=()
    for (( i=${#svcs[@]}-1; i>=0; i-- )); do
        reversed+=( "${svcs[$i]}" )
    done
    local restart_list="${reversed[*]}"
    _STOPPED_SERVICES=()

    if "$DRY_RUN"; then
        log_info "[DRY RUN] Would start on ${host}: ${restart_list}"
        _TRAP_SERVICES_STOPPED=false
        _TRAP_NODE=""
        return 0
    fi

    log_info "Starting services on ${host} (${restart_list}) ..."
    local svc failed=()
    for svc in "${reversed[@]}"; do
        if _ssh "$host" "sudo -n ${REMOTE_SYSTEMCTL} start ${svc}" 2>/dev/null; then
            log_info "  Started: ${svc}"
        else
            log_warn "  Could not start ${svc} on ${host}"
            failed+=( "$svc" )
        fi
    done

    # Restart has been attempted; don't let the EXIT trap retry it
    _TRAP_SERVICES_STOPPED=false
    _TRAP_NODE=""

    if (( ${#failed[@]} > 0 )); then
        _note_error "Could not restart ${failed[*]} on ${host} — it may be left without DNS services"
        return 1
    fi
}

# quiesce_node HOST  →  flushes HOST's card and remounts it read-only (unless QUIESCE_NODE=false), so the image
# holds clean filesystems. Fails when it cannot; call resume_node afterwards either way.
quiesce_node() {
    local host="$1" out
    [[ "$QUIESCE_NODE" == true ]] || return 0
    if "$DRY_RUN"; then
        log_info "[DRY RUN] Would flush ${host} and remount its card read-only"
        return 0
    fi
    log_info "Flushing ${host} and remounting its card read-only ..."
    _TRAP_QUIESCED="$host"
    if ! out="$(_ssh "$host" "sudo -n ${REMOTE_QUIESCE} ro" 2>&1)"; then
        log_error "Could not make the card on ${host} read-only: ${out//$'\n'/ }"
        _note_error "could not make the card on ${host} read-only, so it was not imaged (is ${REMOTE_QUIESCE} installed? run jabs-dns-backup setup)"
        return 1
    fi
    log_info "  ${out//$'\n'/ }"
}

# resume_node  →  remounts the card read-write on the node quiesce_node was run for (retried a few times); does
# nothing when none is read-only. Fails when the card stays read-only: the node's own watchdog then does it later.
resume_node() {
    local host="$_TRAP_QUIESCED" out try
    [[ -n "$host" ]] || return 0
    log_info "Remounting the card on ${host} read-write ..."
    for try in 1 2 3; do
        if out="$(_ssh "$host" "sudo -n ${REMOTE_QUIESCE} rw" 2>&1)"; then
            _TRAP_QUIESCED=""
            log_info "  ${out//$'\n'/ }"
            return 0
        fi
        (( try < 3 )) && sleep "${QUIESCE_RETRY_WAIT:-5}"
    done
    _TRAP_QUIESCED=""
    log_error "Could not remount the card on ${host} read-write: ${out//$'\n'/ }"
    _note_error "the card on ${host} is still read-only (it remounts itself within 3 hours, or run: sudo ${REMOTE_QUIESCE} rw)"
    return 1
}

# -----------------------------------------------------------------------------
# Cleanup trap — ensures services are restarted if the script is interrupted
# -----------------------------------------------------------------------------
_cleanup() {
    local rc=$?
    local stopped_node="" restart_failed=false
    if [[ -n "$_TRAP_QUIESCED" ]]; then
        log_warn "Script interrupted — remounting the card on ${_TRAP_QUIESCED} read-write"
        resume_node || restart_failed=true
    fi
    if "$_TRAP_SERVICES_STOPPED" && [[ -n "$_TRAP_NODE" ]]; then
        stopped_node="$_TRAP_NODE"
        log_warn "Script interrupted — restarting services on ${_TRAP_NODE}"
        start_services "$_TRAP_NODE" || restart_failed=true
    fi

    _stop_progress_heartbeat

    if [[ -n "${CURRENT_RUN_ID:-}" ]]; then
        local duration=$(( $(date +%s) - ${CURRENT_JOB_START_EPOCH:-$(date +%s)} ))
        jabs_event --event-type "backup_complete" --status "stopped" --stage "Stopped" \
            --message "${CURRENT_JOB_NAME} imaging interrupted by script termination (resumes next run)" \
            --run-id "${CURRENT_RUN_ID}" --job-name "${CURRENT_JOB_NAME}" \
            --target-id "${CURRENT_TARGET_ID}" --target-label "${CURRENT_TARGET_LABEL}" \
            --backup-type "Image" --duration-seconds "${duration}" \
            --files-backed-up 0 --bytes-backed-up 0 \
            --error-message "${CURRENT_JOB_NAME} imaging interrupted by script termination (resumes next run)"
        CURRENT_RUN_ID=""
    fi

    if ! "$_EXIT_ALERT_DONE" && ! "$DRY_RUN" && { (( rc != 0 )) || [[ -n "$stopped_node" ]]; }; then
        local detail="dns_backup.sh terminated unexpectedly (exit code ${rc})."
        if [[ -n "$stopped_node" ]]; then
            detail+=" It was interrupted while imaging ${stopped_node}."
            if "$restart_failed"; then
                detail+=" ${LAST_ERROR}"
            else
                detail+=" Services on ${stopped_node} were restarted."
            fi
        fi
        send_email_alert error "${JOB_NAME} terminated unexpectedly" "${detail}"
    fi
}
# INT/TERM must exit explicitly; a bare trap handler would let the script keep running.
trap _cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# -----------------------------------------------------------------------------
# Email alerts
# -----------------------------------------------------------------------------
# Sent directly via emailer.py, independent of the JABS dashboard. A failed or
# unconfigured send is only logged and never aborts the run.

email_enabled() { [[ -n "${EMAIL_SMTP_SERVER}" && -n "${EMAIL_TO_ADDRS}" ]]; }

# _note_error MESSAGE  →  appends to LAST_ERROR (reset per node in image_node)
_note_error() {
    LAST_ERROR="${LAST_ERROR:+${LAST_ERROR}; }$1"
}

# send_email_alert EVENT_TYPE SUBJECT DETAIL
# EVENT_TYPE is error|success|test. Returns 0 sent, 1 failed, 2 skipped
# (email not configured, or this event type is disabled in the conf).
send_email_alert() {
    local event_type="$1" subject="$2" detail="$3"
    email_enabled || return 2

    if ! command -v python3 &>/dev/null || [[ ! -f "${EMAILER}" ]]; then
        log_warn "Email alert not sent: python3 or ${EMAILER} is missing"
        return 1
    fi

    local tag=""
    "$DRY_RUN" && tag="[DRY RUN] "

    local body output rc=0
    printf -v body '%s\n\nHost: %s\nJob:  %s\nTime: %s\nLog:  %s\n' \
        "${tag}${detail}" "${HOSTNAME:-unknown}" "${JOB_NAME}" \
        "$(date '+%Y-%m-%d %H:%M:%S')" "${LOG_FILE}"

    output="$(printf '%s' "${body}" | \
        EMAIL_SMTP_SERVER="${EMAIL_SMTP_SERVER}" EMAIL_SMTP_PORT="${EMAIL_SMTP_PORT}" \
        EMAIL_USE_TLS="${EMAIL_USE_TLS}" EMAIL_TO_ADDRS="${EMAIL_TO_ADDRS}" \
        EMAIL_NOTIFY_ON_ERROR="${EMAIL_NOTIFY_ON_ERROR}" \
        EMAIL_NOTIFY_ON_SUCCESS="${EMAIL_NOTIFY_ON_SUCCESS}" \
        python3 "${EMAILER}" --subject "JABS ${tag}${subject}" \
            --event-type "${event_type}" 2>&1)" || rc=$?

    case "${rc}" in
        0) log_info "${output}" ;;
        2) ;;
        *) log_warn "Email alert failed to send: ${output}"; rc=1 ;;
    esac
    return "${rc}"
}

# _alert_node_failure HOST NODE_NAME
_alert_node_failure() {
    local host="$1" node_name="$2"
    send_email_alert error "${JOB_NAME} failed: ${node_name} (${host})" \
        "Imaging of ${node_name} (${host}) failed: ${LAST_ERROR:-unknown error}"
}

# -----------------------------------------------------------------------------
# JABS agent monitoring
# -----------------------------------------------------------------------------
# Reports each node's imaging run to a JABS dashboard's Agent Monitoring API
# (see docs/AGENTS_API_GUIDE.md in the jabs_dashboard repo). Disabled entirely
# when JABS_DASHBOARD_URL is empty.
#
# JOB_NAME (configurable via dns_backup.conf) is shared across both nodes
# for the whole run; each node's host (DNS1_HOST/DNS2_HOST) is reported as
# that job's target_id/target_label instead — imaging runs aren't dated
# sub-jobs of a target, so a timestamp in target_id/label would just create
# a new, needless target per run in the dashboard's UI.
#
# The dashboard purges its own job records per its own retention policy
# (see the dashboard's README.md Retention Purge section); IMAGE_RETENTION_DAYS
# above only controls this script's own local image files, independent of
# the dashboard's copy of the data. cleanup_old_images() below reports each
# deleted image's filename to the dashboard via jabs_purge so the matching
# run's status flips to "purged" without deleting the dashboard's record.

jabs_enabled() { [[ -n "${JABS_DASHBOARD_URL}" ]]; }

# generate_uuid  →  prints a UUID (for run_id). Only called when JABS is
# enabled, so python3's availability has already been confirmed by then.
generate_uuid() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        python3 -c 'import uuid; print(uuid.uuid4())' 2>/dev/null || date +%s%N
    fi
}

# ensure_job_id  →  sets JOB_ID: the one from dns_backup.conf, else the UUID kept in state/job_id (created, mode 600,
# on the first run). Fails when the id cannot be stored, since a new id every run would create a new job every run.
ensure_job_id() {
    [[ -n "${JOB_ID}" ]] && return 0
    local saved="" new_id
    [[ -r "${JOB_ID_FILE}" ]] && saved="$(tr -d '[:space:]' < "${JOB_ID_FILE}" 2>/dev/null || true)"
    if [[ -n "$saved" ]]; then
        JOB_ID="$saved"
        return 0
    fi
    new_id="$(generate_uuid)"
    if ( umask 077; mkdir -p "$(dirname "${JOB_ID_FILE}")" && printf '%s\n' "$new_id" > "${JOB_ID_FILE}" ) 2>/dev/null; then
        JOB_ID="$new_id"
        log_info "Generated this job's id and saved it in ${JOB_ID_FILE}"
        return 0
    fi
    return 1
}

# _jabs_call SUBCOMMAND [args]...  →  runs jabs_client.py. Fire-and-forget: it never fails the caller. The
# key travels in the environment, not on the command line (where `ps` shows it). The first rejected or
# unreachable request of a run is logged, since the client itself always exits 0.
_JABS_WARNED=false
_jabs_call() {
    local sub="$1"; shift
    local host_args=()
    [[ "$sub" != purge && -n "${JABS_HOSTNAME}" ]] && host_args=(--hostname "${JABS_HOSTNAME}")

    local output
    if ! output="$(JABS_AGENT_KEY="${JABS_AGENT_KEY}" python3 "${JABS_CLIENT}" "$sub" \
            --server-url "${JABS_DASHBOARD_URL}" \
            --timeout "${JABS_TIMEOUT}" \
            ${host_args[@]+"${host_args[@]}"} "$@" 2>&1)"; then
        log_warn "JABS ${sub} failed to send: ${output}"
        return 0
    fi
    if [[ "$output" == *"jabs_client: HTTP "* || "$output" == *"jabs_client: request failed"* ]] \
            && ! "$_JABS_WARNED"; then
        _JABS_WARNED=true
        log_warn "JABS ${sub}: ${output}"
    fi
    return 0
}

# jabs_event [--flag value]...
# Thin wrapper around jabs_client.py's `event` subcommand. Fire-and-forget:
# no-op when JABS is disabled; sent even during --dry-run so the dashboard
# API can be exercised without a real imaging run (the --message is tagged
# "[DRY RUN]" so it's obvious on the dashboard). Any failure (bad response,
# network error, missing python3) is logged as a warning and never aborts the
# calling backup. The job's id (JOB_ID) is added here; callers pass the
# target (--target-id) and every other field, see jabs_client.py --help.
jabs_event() {
    jabs_enabled || return 0

    local args=("$@")
    if "$DRY_RUN"; then
        local i
        for i in "${!args[@]}"; do
            if [[ "${args[$i]}" == "--message" ]]; then
                args[i + 1]="[DRY RUN] ${args[$(( i + 1 ))]}"
                break
            fi
        done
    fi

    _jabs_call event --version "${JABS_AGENT_VERSION}" --agent-type "DNS Backup" --job-id "${JOB_ID}" "${args[@]}"
    return 0
}

# jabs_heartbeat  →  "the script is alive" (POST /api/v2/heartbeat): version, type and host only, no job.
jabs_heartbeat() {
    jabs_enabled || return 0
    _jabs_call heartbeat --version "${JABS_AGENT_VERSION}" --agent-type "DNS Backup"
    return 0
}

# jabs_jobs  →  tells the dashboard what this job copies and when cron runs it, for the Agents page (POST
# /api/v2/jobs). The schedule is JOB_CRON: the script cannot see the crontab, so a set JOB_CRON counts as enabled.
# Each node is a target: id and label are DNS1, DNS2, ..., the same as on its events.
jabs_jobs() {
    jabs_enabled || return 0
    local args=(--job-id "${JOB_ID}" --job-name "${JOB_NAME}" --job-type DNS) i id
    for i in "${!NODE_HOSTS[@]}"; do
        id="$(node_id "$i")"
        args+=(--target "$id" "$id" "${NODE_HOSTS[i]}:${SD_DEVICE}" "${BACKUP_BASE_DIR}/${NODE_HOSTS[i]}/")
    done
    [[ -n "${JOB_CRON}" ]] && args+=(--cron "${JOB_CRON}")
    _jabs_call jobs "${args[@]}"
    return 0
}

# jabs_purge --target-id ID --external-id ID1 [--external-id ID2 ...] [--message M]
# Thin wrapper around jabs_client.py's `purge` subcommand (the job's id is added). Fire-and-forget,
# same semantics as jabs_event (no-op when JABS is disabled, failures logged
# as warnings and never abort the caller). Call right after deleting local
# artifact(s) previously reported via --external-id on a backup_complete event.
jabs_purge() {
    jabs_enabled || return 0

    _jabs_call purge --job-id "${JOB_ID}" "$@"
    return 0
}

# _start_progress_heartbeat run_id job_name target_id target_label start_epoch
# Launches a background loop sending a heartbeat every JABS_PROGRESS_INTERVAL
# seconds while a long dd/gzip pipeline runs, so the dashboard shows the job
# as alive rather than going quiet between the start and completion events.
_start_progress_heartbeat() {
    local run_id="$1" job_name="$2" target_id="$3" target_label="$4" start_epoch="$5"
    jabs_enabled || return 0

    (
        while sleep "${JABS_PROGRESS_INTERVAL}"; do
            local elapsed=$(( $(date +%s) - start_epoch ))
            jabs_event --event-type "heartbeat" --stage "Imaging in progress" \
                --message "${job_name}: still imaging (${elapsed}s elapsed)" \
                --run-id "${run_id}" --job-name "${job_name}" \
                --target-id "${target_id}" --target-label "${target_label}" \
                --backup-type "Image"
        done
    ) &
    JABS_PROGRESS_PID=$!
    disown "${JABS_PROGRESS_PID}" 2>/dev/null || true
}

# Stops the background loop started by _start_progress_heartbeat, if any.
# Safe to call even if none is running (e.g. JABS disabled or --dry-run).
_stop_progress_heartbeat() {
    if [[ -n "${JABS_PROGRESS_PID}" ]]; then
        kill "${JABS_PROGRESS_PID}" 2>/dev/null || true
        wait "${JABS_PROGRESS_PID}" 2>/dev/null || true
        JABS_PROGRESS_PID=""
    fi
}

# parse_dd_progress_line LINE  →  prints "BYTES_DONE BYTES_PER_SEC" on a
# match, or returns 1 on a non-matching line. Matches GNU dd's
# `status=progress` periodic line, e.g.:
#   "5292277248 bytes (5.3 GB, 4.9 GiB) copied, 5 s, 1.1 GB/s"
# dd's rate unit is decimal/SI (kB=1000, not 1024), unlike rsync's.
parse_dd_progress_line() {
    local line="$1"
    if [[ "${line}" =~ ^([0-9]+)\ bytes.*copied,\ [0-9.]+\ s,\ ([0-9.]+)\ ([A-Za-z]+)/s ]]; then
        local bytes_done="${BASH_REMATCH[1]}"
        local rate_value="${BASH_REMATCH[2]}"
        local rate_unit="${BASH_REMATCH[3]}"
        local mult=1
        case "${rate_unit}" in
            kB|KB) mult=1000 ;;
            MB) mult=1000000 ;;
            GB) mult=1000000000 ;;
            TB) mult=1000000000000 ;;
        esac
        local bps
        bps="$(echo "scale=0; (${rate_value}*${mult})/1" | bc)"
        echo "${bytes_done} ${bps}"
        return 0
    fi
    return 1
}

# watch_dd_progress RUN_ID JOB_NAME TARGET_ID  →  reads dd's status=progress
# lines from stdin (after \r→\n translation), throttling both the local log
# and the JABS progress POST to ~JABS_DD_PROGRESS_INTERVAL wall-clock seconds
# (no percent/ETA available for a raw block device copy, so there's no
# per-percent throttle here, unlike the other agents). Best-effort: a parse
# miss on any line is just skipped.
watch_dd_progress() {
    local run_id="$1" job_name="$2" target_id="$3"
    local last_post=0 line parsed bytes_done bps now
    while IFS= read -r line; do
        parsed="$(parse_dd_progress_line "${line}")" || continue
        bytes_done="${parsed%% *}"
        bps="${parsed##* }"
        now="$(date +%s)"
        if (( now - last_post >= JABS_DD_PROGRESS_INTERVAL )); then
            last_post=${now}
            log_info "Imaging ${target_id}: ${bytes_done} bytes copied (${bps} B/s)"
            jabs_event --event-type "heartbeat" --stage "Imaging in progress" \
                --message "Imaging ${target_id} in progress" \
                --run-id "${run_id}" --job-name "${job_name}" --target-id "${target_id}" \
                --backup-type "Image" \
                --bytes-backed-up "${bytes_done}" --bytes-per-second "${bps}"
        fi
    done
}

# stream_image HOST RUN_ID JOB_NAME TARGET_ID FILE  →  streams the node's card through gzip into FILE; fails when
# ssh or gzip does. With a dashboard, dd's progress is watched and reported meanwhile. The watcher is started after
# the pipe to gzip is set up, so its stdout would be the image: it writes to the saved original stdout instead.
stream_image() {
    local host="$1" run_id="$2" job_name="$3" target_id="$4" file="$5" out_fd rc=0
    if jabs_enabled; then
        exec {out_fd}>&1
        _ssh "$host" "sudo -n ${REMOTE_DD} if=${SD_DEVICE} bs=4M status=progress" \
            2> >(stdbuf -oL tr '\r' '\n' | watch_dd_progress "${run_id}" "${job_name}" "${target_id}" >&"${out_fd}") \
            | gzip > "$file" || rc=1
        wait
        exec {out_fd}>&-
    else
        _ssh "$host" "sudo -n ${REMOTE_DD} if=${SD_DEVICE} bs=4M 2>/dev/null" | gzip > "$file" || rc=1
    fi
    return "$rc"
}

# -----------------------------------------------------------------------------
# Image integrity
# -----------------------------------------------------------------------------
# device_bytes HOST  →  prints the size of the node's SD card in bytes (from sysfs, no sudo needed), or nothing.
device_bytes() {
    local host="$1" dev sectors
    dev="$(basename "${SD_DEVICE}")"
    sectors="$(_ssh "$host" "cat /sys/block/${dev}/size" 2>/dev/null | tr -d '[:space:]')" || return 0
    [[ "$sectors" =~ ^[0-9]+$ ]] || return 0
    printf '%s' "$(( sectors * 512 ))"
}

# verify_image FILE [EXPECTED_BYTES]  →  reads the whole image back: it must be a valid gzip stream, not empty, and
# when the card's size is known decompress to exactly that many bytes. Prints the reason on failure.
verify_image() {
    local file="$1" expected="${2:-}" actual
    if ! actual="$(gzip -dc -- "$file" 2>/dev/null | wc -c)" || [[ ! "$actual" =~ ^[0-9]+$ ]]; then
        echo "the image is not a valid gzip stream"
        return 1
    fi
    if (( actual == 0 )); then
        echo "the image is empty"
        return 1
    fi
    if [[ -n "$expected" ]] && (( actual != expected )); then
        echo "the image holds ${actual} bytes but the card has ${expected}"
        return 1
    fi
    return 0
}

# check_filesystems FILE  →  reads the ext filesystems' state out of the image (image_check.py). One that needs journal
# recovery was copied while mounted read-write: that fails when QUIESCE_NODE=true and only warns otherwise. An image
# that cannot be examined (no python3, no ext partition) is warned about, not failed.
check_filesystems() {
    local file="$1" note rc=0
    note="$(python3 "${SCRIPT_DIR}/image_check.py" "$file" 2>&1)" || rc=$?
    case "$rc" in
        0) log_info "Filesystems in the image: ${note}" ;;
        1)
            if [[ "$QUIESCE_NODE" == true ]]; then
                log_error "Image check failed: ${note}"
                _note_error "image check failed: ${note}"
                return 1
            fi
            log_warn "${note} (expected with QUIESCE_NODE=false: the image is only crash-consistent)"
            ;;
        *) log_warn "Could not check the filesystems in the image: ${note}" ;;
    esac
    return 0
}

# finalize_image TMP FINAL [EXPECTED_BYTES]  →  verifies TMP (unless VERIFY_IMAGE=false), moves it to FINAL, makes
# it mode 600 and writes FINAL.sha256. Fails, leaving nothing at FINAL, when the check does not pass.
finalize_image() {
    local tmp="$1" final="$2" expected="${3:-}" reason
    if [[ "$VERIFY_IMAGE" == true ]]; then
        log_info "Verifying $(basename "$final") ..."
        if ! reason="$(verify_image "$tmp" "$expected")"; then
            log_error "Image check failed: ${reason}"
            _note_error "image check failed: ${reason}"
            rm -f "$tmp"
            return 1
        fi
        [[ -n "$expected" ]] || log_warn "The card's size is unknown, so only the gzip stream was checked"
        check_filesystems "$tmp" || { rm -f "$tmp"; return 1; }
    fi
    mv -- "$tmp" "$final" || { _note_error "cannot move the image into place"; return 1; }
    chmod 600 "$final"
    if [[ "$VERIFY_IMAGE" == true ]]; then
        if ( umask 077; cd "$(dirname "$final")" && sha256sum -- "$(basename "$final")" > "$(basename "$final").sha256" ); then
            log_info "Checksum saved: $(basename "$final").sha256"
        else
            log_warn "Could not write the checksum file for $(basename "$final")"
        fi
    fi
}

# -----------------------------------------------------------------------------
# Image a single node
# -----------------------------------------------------------------------------
image_node() {
    local host="$1"
    local node_name="$2"
    local job_name="${JOB_NAME}"
    local outdir="${BACKUP_BASE_DIR}/${host}"
    local outfile="${outdir}/sd_image_${TIMESTAMP}.img.gz"

    LAST_ERROR=""
    log_info "========================================"
    log_info "Imaging node: ${host}"
    log_info "  Source:      ${host}:${SD_DEVICE}"
    log_info "  Destination: ${outfile}"
    log_info "========================================"

    if ! "$DRY_RUN"; then
        mkdir -p "$outdir" || { log_error "Cannot create directory: ${outdir}"; _note_error "Cannot create directory ${outdir}"; return 1; }
    fi

    # ── JABS: one run_id/job target per node per run (a new dated image) ──
    # job_name (JOB_NAME) is shared across both nodes for the whole run; the
    # target is node_name (DNS1/DNS2), stable even if DNS1_HOST/DNS2_HOST
    # (the IP/hostname used for SSH) changes.
    local run_id=""
    jabs_enabled && run_id="$(generate_uuid)"
    local target_id="${node_name}"
    local target_label="${node_name}"

    # Track this job as "in flight" so the EXIT trap can finalize it as
    # "stopped" if the script is interrupted before we reach one of the
    # normal completion points below (cleared right before every return).
    if jabs_enabled; then
        CURRENT_RUN_ID="${run_id}"
        CURRENT_JOB_NAME="${job_name}"
        CURRENT_TARGET_ID="${target_id}"
        CURRENT_TARGET_LABEL="${target_label}"
        CURRENT_JOB_START_EPOCH="$(date +%s)"
    fi

    jabs_event \
        --event-type "heartbeat" \
        --message "Starting SD image: ${host}" \
        --stage "Starting image" \
        --run-id "${run_id}" \
        --job-run-id "${JOB_RUN_ID}" \
        --job-name "${job_name}" \
        --backup-type "Image" \
        --target-id "${target_id}" \
        --target-label "${target_label}" \
        --source "${host}:${SD_DEVICE}" \
        --destination "${outfile}"

    if ! wait_for_peer "$host"; then
        log_error "No other node is serving; ${host} is left running"
        _note_error "no other node was serving within ${PEER_WAIT_SECONDS}s, so ${host} was not stopped"
        jabs_event --event-type "error" --status "failed" \
            --message "SD image skipped: ${host}" --stage "Error" \
            --run-id "${run_id}" --job-name "${job_name}" --target-id "${target_id}" \
            --target-label "${target_label}" --backup-type "Image" \
            --duration-seconds 0 \
            --error-message "${LAST_ERROR}"
        CURRENT_RUN_ID=""
        return 1
    fi

    local expected_bytes=""
    "$DRY_RUN" || expected_bytes="$(device_bytes "$host")"

    if ! stop_services "$host"; then
        # Put back whatever was already stopped; the EXIT trap stays armed until start_services has run.
        start_services "$host" || true
        jabs_event --event-type "error" --status "failed" \
            --message "SD image failed: ${host}" --stage "Error" \
            --run-id "${run_id}" --job-name "${job_name}" --target-id "${target_id}" \
            --target-label "${target_label}" --backup-type "Image" \
            --duration-seconds 0 \
            --error-message "${LAST_ERROR}"
        CURRENT_RUN_ID=""
        return 1
    fi

    log_info "Waiting ${FAILOVER_WAIT}s for keepalived VIP failover to peer ..."
    "$DRY_RUN" || sleep "$FAILOVER_WAIT"

    local imaging_failed=false image_pending=false tmp_file="${outfile}.tmp"
    local image_start_epoch
    image_start_epoch="$(date +%s)"

    # A card that cannot be made read-only is not imaged: the copy would only be crash-consistent.
    quiesce_node "$host" || imaging_failed=true

    if ! "$imaging_failed"; then
        log_info "Starting SD card image — this will take a while ..."
        _start_progress_heartbeat "${run_id}" "${host}" "${target_id}" "${target_label}" "${image_start_epoch}"
    fi

    if "$imaging_failed"; then
        :
    elif "$DRY_RUN"; then
        log_info "[DRY RUN] Would run: ssh ${SSH_USER}@${host} 'sudo -n ${REMOTE_DD} if=${SD_DEVICE} bs=4M 2>/dev/null' | gzip > ${outfile}"
    else
        local dd_ok=false
        # The image holds the node's whole disk: never readable by group or others, even briefly.
        local old_umask
        old_umask="$(umask)"
        umask 077
        stream_image "$host" "$run_id" "$job_name" "$target_id" "$tmp_file" && dd_ok=true
        umask "$old_umask"
        if "$dd_ok"; then
            # Checked and moved into place once the node's services are back (reading it takes a while).
            image_pending=true
        else
            log_error "dd/gzip pipeline failed for ${host}"
            _note_error "dd/gzip pipeline failed for ${host}"
            rm -f "$tmp_file"
            imaging_failed=true
        fi
    fi

    _stop_progress_heartbeat

    local services_failed=false
    resume_node || services_failed=true
    start_services "$host" || services_failed=true

    if "$image_pending"; then
        if finalize_image "$tmp_file" "$outfile" "$expected_bytes"; then
            log_info "Image saved: $(basename "$outfile") ($(du -sh "$outfile" | cut -f1))"
        else
            imaging_failed=true
        fi
    fi

    local duration=$(( $(date +%s) - image_start_epoch ))

    if "$imaging_failed"; then
        jabs_event --event-type "error" --status "failed" \
            --message "SD image failed: ${host}" --stage "Error" \
            --run-id "${run_id}" --job-name "${job_name}" --target-id "${target_id}" \
            --target-label "${target_label}" --backup-type "Image" \
            --duration-seconds "${duration}" \
            --error-message "${LAST_ERROR:-imaging failed for ${host}}"
        CURRENT_RUN_ID=""
        return 1
    fi

    local bytes_backed_up=0
    "$DRY_RUN" || bytes_backed_up="$(stat -c%s "$outfile" 2>/dev/null || echo 0)"
    jabs_event --event-type "backup_complete" --status "success" \
        --message "SD image complete" --stage "Completed" \
        --run-id "${run_id}" --job-name "${job_name}" --target-id "${target_id}" \
        --target-label "${target_label}" --backup-type "Image" \
        --duration-seconds "${duration}" \
        --files-backed-up 1 --bytes-backed-up "${bytes_backed_up}" \
        --external-id "$(basename "$outfile")"
    CURRENT_RUN_ID=""

    # The image itself is fine, but the node still needs attention.
    "$services_failed" && return 1

    log_info "Waiting ${REJOIN_WAIT}s for ${host} to fully rejoin before imaging peer ..."
    "$DRY_RUN" || sleep "$REJOIN_WAIT"

    return 0
}

# -----------------------------------------------------------------------------
# Remove old image files
# -----------------------------------------------------------------------------
# prune_candidates DIR  →  prints (NUL-separated) the images in DIR to delete. Images are ordered newest first by
# name (the timestamp in it); the newest IMAGE_KEEP_MIN are never listed, then an image goes when it is older than
# IMAGE_RETENTION_DAYS or beyond the newest IMAGE_KEEP_COUNT (each limit is off at 0).
prune_candidates() {
    local dir="$1" file index=0 now mtime
    now="$(date +%s)"
    while IFS= read -r -d '' file; do
        index=$(( index + 1 ))
        (( index <= IMAGE_KEEP_MIN )) && continue
        mtime="$(stat -c %Y -- "$file" 2>/dev/null)" || continue
        if (( IMAGE_RETENTION_DAYS > 0 && now - mtime > IMAGE_RETENTION_DAYS * 86400 )) \
                || (( IMAGE_KEEP_COUNT > 0 && index > IMAGE_KEEP_COUNT )); then
            printf '%s\0' "$file"
        fi
    done < <(find "$dir" -maxdepth 1 -name 'sd_image_*.img.gz' -print0 2>/dev/null | sort -zr)
}

cleanup_old_images() {
    if (( IMAGE_RETENTION_DAYS == 0 && IMAGE_KEEP_COUNT == 0 )); then
        return 0
    fi

    log_info "--- Cleanup: images older than ${IMAGE_RETENTION_DAYS} days (0 = no limit) or beyond the newest ${IMAGE_KEEP_COUNT} (0 = no limit); the newest ${IMAGE_KEEP_MIN} are kept ---"

    local host node_name removed=0 i
    for i in "${!NODE_HOSTS[@]}"; do
        node_name="$(node_id "$i")"
        host="${NODE_HOSTS[i]}"
        local dir="${BACKUP_BASE_DIR}/${host}"
        [[ -d "$dir" ]] || continue

        if "$DRY_RUN"; then
            local count
            count=$(prune_candidates "$dir" | tr -cd '\0' | wc -c)
            log_info "[DRY RUN] Would remove ${count} image(s) from ${dir}"
            continue
        fi

        local -a purged_names=()
        while IFS= read -r -d '' old_file; do
            log_info "Removing old image: ${old_file}"
            # Only an image that is really gone is reported as purged.
            if rm -f -- "$old_file"; then
                rm -f -- "${old_file}.sha256"
                purged_names+=("$(basename "$old_file")")
                (( removed++ )) || true
            else
                log_error "Could not remove old image: ${old_file}"
            fi
        done < <(prune_candidates "$dir")

        if (( ${#purged_names[@]} > 0 )); then
            # The target is the node (DNS1, DNS2, ...), the same id its events carry.
            local -a purge_args=(--target-id "${node_name}")
            local name
            for name in "${purged_names[@]}"; do
                purge_args+=(--external-id "${name}")
            done
            jabs_purge "${purge_args[@]}" \
                --message "Removed ${#purged_names[@]} old image(s)"
        fi
    done

    if (( removed > 0 )); then
        log_info "Removed ${removed} old image(s)"
    else
        "$DRY_RUN" || log_info "No old images to remove"
    fi

    # Scrub old run logs on the same schedule as the images they document.
    (( IMAGE_RETENTION_DAYS > 0 )) || return 0
    if "$DRY_RUN"; then
        local log_count
        log_count=$(find "$LOG_DIR" -maxdepth 1 -name 'sd_image_backup_*.log' \
            -mtime "+${IMAGE_RETENTION_DAYS}" 2>/dev/null | wc -l)
        log_info "[DRY RUN] Would remove ${log_count} log file(s) older than ${IMAGE_RETENTION_DAYS} days from ${LOG_DIR}"
        return 0
    fi

    local removed_logs=0
    while IFS= read -r -d '' old_log; do
        [[ "$old_log" == "$LOG_FILE" ]] && continue  # never delete the log of the run currently writing it
        log_info "Removing old log: ${old_log}"
        rm -f "$old_log"
        (( removed_logs++ )) || true
    done < <(find "$LOG_DIR" -maxdepth 1 -name 'sd_image_backup_*.log' \
                 -mtime "+${IMAGE_RETENTION_DAYS}" -print0 2>/dev/null)

    if (( removed_logs > 0 )); then
        log_info "Removed ${removed_logs} old log file(s)"
    fi
}

# -----------------------------------------------------------------------------
# Usage / help
# -----------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Creates compressed SD card images of the HA DNS nodes via SSH, written to the
NAS, one node at a time. Services are stopped on a node before imaging
(keepalived hands the VIP to a peer for zero downtime) and restarted after.

Run from your workstation, as root by cron. Needs SSH key authentication with
host keys pinned in state/known_hosts and a narrow passwordless sudo rule on
each node. The jabs-dns-backup command sets all of that up (see docs/install.md).

Options:
  --dry-run        Show what would be done without creating images
  --check          Check the settings, NAS, nodes, sudo rights, dashboard and cron; change nothing
  --print-sudoers  Print the sudoers.d file the nodes need (for SSH_USER, SD_DEVICE and STOP_SERVICES)
  --test-email     Send a test alert email using the EMAIL_* settings and exit
  --help           Show this help message

Configuration is read from dns_backup.conf in the same directory as this script.
Dashboard settings (JABS_DASHBOARD_URL, JABS_AGENT_KEY) and email credentials (JABS_SMTP_USERNAME/JABS_SMTP_PASSWORD) are read from .env.
Images are written to: ${BACKUP_BASE_DIR}/<node>/sd_image_<timestamp>.img.gz (+ .sha256)

To restore a node from an image, use: jabs-dns-backup restore IMAGE DEVICE
EOF
    exit 0
}

# -----------------------------------------------------------------------------
# Preflight checks
# -----------------------------------------------------------------------------
# free_gb DIR  →  prints the whole GB available on the filesystem of DIR.
free_gb() {
    local kb
    kb="$(df -Pk "$1" 2>/dev/null | awk 'NR==2 {print $4}')"
    [[ "$kb" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$(( kb / 1024 / 1024 ))"
}

preflight_checks() {
    local tool
    log_info "Nodes: ${NODE_HOSTS[*]}"
    log_info "SSH user: ${SSH_USER}   SD device: ${SD_DEVICE}"
    log_info "Backup base: ${BACKUP_BASE_DIR}"

    for tool in ssh gzip wc sha256sum flock; do
        command -v "$tool" &>/dev/null || die "${tool} is not installed"
    done

    if jabs_enabled; then
        command -v python3 &>/dev/null || die "JABS_DASHBOARD_URL is set but python3 is not installed"
        command -v stdbuf &>/dev/null || die "JABS_DASHBOARD_URL is set but stdbuf is not installed (required for progress reporting)"
        command -v bc &>/dev/null || die "JABS_DASHBOARD_URL is set but bc is not installed (required for progress reporting)"
        [[ -f "${JABS_CLIENT}" ]] || die "JABS_DASHBOARD_URL is set but ${JABS_CLIENT} is missing"
        [[ -z "${JABS_AGENT_KEY}" ]] && die "JABS_DASHBOARD_URL is set but JABS_AGENT_KEY is empty — register this agent on the dashboard's Agents page and set its API key"
    fi

    if email_enabled; then
        # Warn only: a broken alert setup must not block the backup itself.
        if ! command -v python3 &>/dev/null || [[ ! -f "${EMAILER}" ]]; then
            log_warn "Email alerts are configured but python3 or ${EMAILER} is missing — alerts will not be sent"
        fi
    else
        log_warn "Email alerts are not configured (EMAIL_SMTP_SERVER/EMAIL_TO_ADDRS) — failures will not be emailed"
    fi

    if ! "$DRY_RUN"; then
        # NAS mount
        mountpoint -q "$NAS_MOUNT" || die "NAS mount ${NAS_MOUNT} is not mounted — aborting"
        [[ -w "$NAS_MOUNT" ]]      || die "NAS mount ${NAS_MOUNT} is not writable — aborting"
        if (( MIN_FREE_GB > 0 )); then
            local free
            if free="$(free_gb "$NAS_MOUNT")" && (( free < MIN_FREE_GB )); then
                die "Only ${free} GB free on ${NAS_MOUNT} (MIN_FREE_GB=${MIN_FREE_GB}) — aborting"
            fi
        fi
    fi

    [[ -s "${KNOWN_HOSTS_FILE}" ]] \
        || die "No pinned host keys in ${KNOWN_HOSTS_FILE}. Run: jabs-dns-backup setup"

    # SSH connectivity (BatchMode=yes ensures we fail fast if keys aren't set up)
    # Checked even during --dry-run so a bad host/IP is caught up front.
    local host node_name run_id missing i
    for i in "${!NODE_HOSTS[@]}"; do
        host="${NODE_HOSTS[i]}"
        node_name="$(node_id "$i")"
        if ! _ssh "$host" true 2>/dev/null; then
            run_id=""
            jabs_enabled && run_id="$(generate_uuid)"
            jabs_event --event-type "error" --stage "Error" --status "failed" \
                --run-id "${run_id}" --job-name "${JOB_NAME}" --target-id "${node_name}" \
                --backup-type "Image" --duration-seconds 0 \
                --message "${node_name} preflight SSH check failed (${host})" \
                --error-message "Cannot SSH to ${host} as ${SSH_USER} without a password prompt"
            die "Cannot SSH to ${host} as ${SSH_USER} without a password prompt, or its host key is not pinned.
  Run: jabs-dns-backup setup"
        fi
        log_info "SSH OK: ${host}"
        if missing="$(node_sudo_missing "$host")"; then
            log_info "sudo OK: ${host}"
        else
            die "${host} asks ${SSH_USER} for a password to run: ${missing//$'\n'/; }
  On each node, install the sudoers file printed by: jabs-dns-backup sudoers"
        fi
    done
}

# -----------------------------------------------------------------------------
# --check: a read-only report on the whole setup
# -----------------------------------------------------------------------------
CHECK_FAILS=0
_ck() {  # _ck ok|warn|fail MESSAGE
    local color="" reset=""
    if [[ -t 1 ]]; then
        reset=$'\033[0m'
        case "$1" in ok) color=$'\033[32m' ;; warn) color=$'\033[33m' ;; fail) color=$'\033[31m' ;; esac
    fi
    printf '  %s%-4s%s  %s\n' "$color" "$1" "$reset" "$2"
    [[ "$1" == fail ]] && CHECK_FAILS=$(( CHECK_FAILS + 1 ))
    return 0
}

# cron_entry  →  prints the five schedule fields of this agent's cron entry, if /etc/cron.d (or CRON_DIR) has one.
cron_entry() {
    local file
    for file in "${CRON_DIR:-/etc/cron.d}/jabs-dns-backup" "${CRON_DIR:-/etc/cron.d}/dns_backup"; do
        [[ -r "$file" ]] || continue
        awk '/^[[:space:]]*[0-9*]/ && /jabs-dns-backup|dns_backup/ {print $1, $2, $3, $4, $5; exit}' "$file"
        return 0
    done
}

run_checks() {
    local problem tool host i id out line free
    echo "dns_backup.sh ${SCRIPT_VERSION} — checking ${SCRIPT_DIR}"
    if out="$(validate_config)"; then
        _ck ok "settings are valid"
    else
        while IFS= read -r problem; do _ck fail "$problem"; done <<< "$out"
        return 1
    fi

    for tool in ssh gzip wc sha256sum flock; do
        if command -v "$tool" &>/dev/null; then _ck ok "${tool} found"; else _ck fail "${tool} is not installed"; fi
    done
    if jabs_enabled || email_enabled || [[ "$VERIFY_IMAGE" == true ]]; then
        if command -v python3 &>/dev/null; then _ck ok "python3 found"; else _ck fail "python3 is not installed (dashboard, email or image checks need it)"; fi
    fi
    if jabs_enabled; then
        for tool in stdbuf bc; do
            if command -v "$tool" &>/dev/null; then _ck ok "${tool} found"; else _ck fail "${tool} is not installed (dashboard progress needs it)"; fi
        done
    fi
    if [[ -n "$DNS_CHECK_NAME" ]]; then
        if command -v dig &>/dev/null; then _ck ok "dig found"; else _ck warn "dig is not installed: DNS_CHECK_NAME is not checked"; fi
    fi

    if mountpoint -q "$NAS_MOUNT"; then
        _ck ok "NAS ${NAS_MOUNT} is mounted"
        if [[ -w "$NAS_MOUNT" ]]; then _ck ok "NAS is writable"; else _ck fail "NAS ${NAS_MOUNT} is not writable"; fi
        if free="$(free_gb "$NAS_MOUNT")"; then
            if (( MIN_FREE_GB > 0 && free < MIN_FREE_GB )); then
                _ck fail "${free} GB free on the NAS, below MIN_FREE_GB=${MIN_FREE_GB}"
            else
                _ck ok "${free} GB free on the NAS"
            fi
        fi
    else
        _ck fail "NAS ${NAS_MOUNT} is not mounted"
    fi

    if [[ -r "$SSH_KEY" ]]; then
        _ck ok "SSH key ${SSH_KEY}"
    else
        _ck warn "no key at ${SSH_KEY}; ssh falls back to its default keys (jabs-dns-backup setup makes one)"
    fi
    if [[ -s "$KNOWN_HOSTS_FILE" ]]; then
        _ck ok "host keys pinned in ${KNOWN_HOSTS_FILE}"
    else
        _ck fail "no pinned host keys in ${KNOWN_HOSTS_FILE}: run jabs-dns-backup setup"
    fi

    local bytes
    for i in "${!NODE_HOSTS[@]}"; do
        host="${NODE_HOSTS[i]}"
        id="$(node_id "$i")"
        if ! _ssh "$host" true 2>/dev/null; then
            _ck fail "${id} ${host}: cannot SSH as ${SSH_USER} (key not installed, or host key not pinned)"
            continue
        fi
        _ck ok "${id} ${host}: SSH works"
        if out="$(node_sudo_missing "$host")"; then
            _ck ok "${id} ${host}: sudo allows exactly what is needed"
        else
            _ck fail "${id} ${host}: sudo asks for a password to run: ${out//$'\n'/; } (jabs-dns-backup sudoers)"
        fi
        if [[ "$QUIESCE_NODE" == true ]]; then
            case "$(node_helper_state "$host")" in
                current) _ck ok "${id} ${host}: read-only helper ${REMOTE_QUIESCE} is installed" ;;
                outdated) _ck fail "${id} ${host}: ${REMOTE_QUIESCE} is not this version's (jabs-dns-backup setup)" ;;
                *) _ck fail "${id} ${host}: ${REMOTE_QUIESCE} is missing (jabs-dns-backup setup, or QUIESCE_NODE=false)" ;;
            esac
        fi
        if node_healthy "$host"; then
            _ck ok "${id} ${host}: ${STOP_SERVICES} active${DNS_CHECK_NAME:+, answers ${DNS_CHECK_NAME}}"
        else
            _ck warn "${id} ${host}: not serving now, so it could not cover for a peer"
        fi
        bytes="$(device_bytes "$host")"
        if [[ -n "$bytes" ]]; then
            _ck ok "${id} ${host}: card size readable ($(( bytes / 1000000000 )) GB)"
        else
            _ck warn "${id} ${host}: cannot read the size of ${SD_DEVICE}; images are only checked as gzip"
        fi
    done

    if jabs_enabled; then
        if [[ -z "$JABS_AGENT_KEY" ]]; then
            _ck fail "JABS_DASHBOARD_URL is set but JABS_AGENT_KEY is empty"
        else
            out="$(JABS_AGENT_KEY="${JABS_AGENT_KEY}" python3 "${JABS_CLIENT}" heartbeat --server-url "${JABS_DASHBOARD_URL}" \
                --timeout "${JABS_TIMEOUT}" --version "${JABS_AGENT_VERSION}" --agent-type "DNS Backup" \
                ${JABS_HOSTNAME:+--hostname "${JABS_HOSTNAME}"} 2>&1)" || out="jabs_client failed to run"
            if [[ "$out" == *"jabs_client"* && "$out" != "jabs_client: OK"* ]]; then
                _ck fail "dashboard ${JABS_DASHBOARD_URL}: ${out}"
            else
                _ck ok "dashboard ${JABS_DASHBOARD_URL} accepted a heartbeat"
            fi
        fi
    else
        _ck warn "dashboard reporting is off (JABS_DASHBOARD_URL is empty)"
    fi
    if email_enabled; then
        _ck ok "email alerts go to ${EMAIL_TO_ADDRS} (send one with: jabs-dns-backup test-email)"
    else
        _ck warn "email alerts are off (EMAIL_SMTP_SERVER / EMAIL_TO_ADDRS)"
    fi

    line="$(cron_entry)"
    if [[ -z "$line" ]]; then
        _ck warn "no cron entry found in ${CRON_DIR:-/etc/cron.d}: nothing runs this on a schedule (deploy/install.sh --schedule)"
    else
        out="$(python3 "${SCRIPT_DIR}/cron_next.py" "$line" 2>/dev/null)" || out="unknown"
        _ck ok "cron: ${line}; next run ${out}"
        if [[ "$line" != "${JOB_CRON}" ]]; then
            _ck warn "JOB_CRON is '${JOB_CRON}' but cron runs '${line}': the dashboard shows the wrong schedule"
        fi
    fi

    if (( CHECK_FAILS == 0 )); then echo "All checks passed."; else echo "${CHECK_FAILS} check(s) failed."; fi
    (( CHECK_FAILS == 0 ))
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
main() {
    for arg in "$@"; do
        case "$arg" in
            --dry-run) DRY_RUN=true ;;
            --check) CHECK_ONLY=true ;;
            --print-sudoers) PRINT_SUDOERS=true ;;
            --test-email) TEST_EMAIL=true ;;
            --help|-h) usage ;;
            *)
                log_error "Unknown argument: ${arg}. Use --help for usage."
                _EXIT_ALERT_DONE=true  # usage error, not a backup failure
                exit 1
                ;;
        esac
    done

    build_ssh_opts

    if "$PRINT_SUDOERS"; then
        _EXIT_ALERT_DONE=true
        validate_config >&2 || exit 1
        print_sudoers
        exit 0
    fi

    if "$CHECK_ONLY"; then
        _EXIT_ALERT_DONE=true
        run_checks
        exit $?
    fi

    if "$TEST_EMAIL"; then
        _EXIT_ALERT_DONE=true
        email_enabled || { log_error "Email is not configured: set EMAIL_SMTP_SERVER and EMAIL_TO_ADDRS in dns_backup.conf"; exit 1; }
        send_email_alert test "${JOB_NAME} test email" "This is a test alert from dns_backup.sh. Email alerts are working."
        exit $?
    fi

    # Ensure log directory exists before first log_info call
    if ! "$DRY_RUN"; then
        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    fi

    log_info "========================================================"
    log_info "dns_backup.sh ${SCRIPT_VERSION} started"
    "$DRY_RUN" && log_info "(dry-run mode — no files will be written)"
    log_info "========================================================"

    local warning problems
    for warning in ${STARTUP_WARNINGS[@]+"${STARTUP_WARNINGS[@]}"}; do
        _log_write "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN ] ${warning}" "$LOG_FILE"
    done

    if ! problems="$(validate_config)"; then
        die "Invalid settings in dns_backup.conf: ${problems//$'\n'/; }"
    fi

    command -v flock &>/dev/null || die "flock is not installed"
    local lock_rc=0
    acquire_lock || lock_rc=$?
    case "$lock_rc" in
        0) ;;
        1) die "Another run is already in progress (lock ${LOCK_FILE}); this one did nothing" ;;
        *) die "Cannot create the run lock ${LOCK_FILE}" ;;
    esac

    if jabs_enabled && ! ensure_job_id; then
        log_warn "Cannot save the job id to ${JOB_ID_FILE}; dashboard reporting is disabled for this run (set JOB_ID in dns_backup.conf or make state/ writable)"
        JABS_DASHBOARD_URL=""
    fi

    if "$JABS_SECRETS_IN_CONF"; then
        log_warn "dns_backup.conf sets JABS_DASHBOARD_URL/JABS_AGENT_KEY; they are ignored. Move them to ${ENV_FILE}"
    fi

    preflight_checks

    # ── JABS — bare heartbeat ──────────────────────────────────────────────
    # No job: the dashboard just records that this agent is alive, with its
    # version and host. Sent once per run regardless of whether any node
    # ends up imaging successfully. JOB_CRON (if set) is reported by
    # jabs_jobs below for the dashboard's "Next run" column.
    jabs_heartbeat
    jabs_jobs

    # One ID shared by all nodes imaged in this invocation, distinct from
    # each node's own run_id — lets the dashboard group them into a single
    # "job run" and use its earliest start, not any node's individually.
    JOB_RUN_ID="$(generate_uuid)"

    local host id i
    for i in "${!NODE_HOSTS[@]}"; do
        host="${NODE_HOSTS[i]}"
        id="$(node_id "$i")"
        (( i > 0 )) && jabs_heartbeat
        if image_node "$host" "$id"; then
            log_info "Node ${host}: image complete"
        else
            log_error "Node ${host}: image FAILED"
            (( ERRORS++ )) || true
            _alert_node_failure "$host" "$id"
        fi
    done

    cleanup_old_images

    jabs_heartbeat

    log_info "========================================================"
    if (( ERRORS == 0 )); then
        log_info "All SD image backups completed successfully"
        log_info "Log: ${LOG_FILE}"
        send_email_alert success "${JOB_NAME} completed" \
            "All ${#NODE_HOSTS[@]} DNS nodes (${NODE_HOSTS[*]}) were imaged successfully."
    else
        log_warn "Completed with ${ERRORS} failure(s) — review log: ${LOG_FILE}"
    fi
    log_info "========================================================"

    _EXIT_ALERT_DONE=true  # per-node failures were already emailed above
    (( ERRORS == 0 ))
}

# Run only when executed, so tests can source the functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi

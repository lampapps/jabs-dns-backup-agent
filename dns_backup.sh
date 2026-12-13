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
# Run from your WORKSTATION (not on the RPi). Requires SSH key-based
# authentication with passwordless sudo for 'dd' and 'systemctl' on each node.
#
# Usage:
#   ./dns_backup.sh [--dry-run] [--test-email] [--help]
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
# Cron example (weekly, Tuesdays at 01:00, on your workstation):
#   0 1 * * 2 /usr/local/sbin/dns_backup.sh
# =============================================================================

set -uo pipefail

# -----------------------------------------------------------------------------
# CONFIGURATION — defaults; override in dns_backup.conf or environment
# -----------------------------------------------------------------------------
DNS1_HOST="${DNS1_HOST:-dns1}"        # hostname or IP of first node
DNS2_HOST="${DNS2_HOST:-dns2}"        # hostname or IP of second node
SSH_USER="${SSH_USER:-pi}"            # SSH login user on each node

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

# NAS mount point — must be mounted and writable on this workstation
NAS_MOUNT="${NAS_MOUNT:-/mnt/nas-unas}"
BACKUP_BASE_DIR="${BACKUP_BASE_DIR:-${NAS_MOUNT}/backups}"

# Days to keep old image files per node (0 = keep forever)
IMAGE_RETENTION_DAYS="${IMAGE_RETENTION_DAYS:-90}"

# -----------------------------------------------------------------------------
# Load config file (must be owner-readable only — may contain SSH details)
# -----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly CONFIG_FILE="${SCRIPT_DIR}/dns_backup.conf"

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
readonly JOB_ID_FILE="${SCRIPT_DIR}/state/job_id"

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

# Logs live locally next to the script (same style as the other JABS agents),
# not on the NAS alongside the images. Old logs are pruned in
# cleanup_old_images(), alongside their associated image files.
readonly LOG_DIR="${SCRIPT_DIR}/logs"
readonly LOG_FILE="${LOG_DIR}/sd_image_backup_${TIMESTAMP}.log"

DRY_RUN=false
TEST_EMAIL=false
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
_ssh() {
    local host="$1"; shift
    ssh -o ConnectTimeout=15 -o BatchMode=yes "${SSH_USER}@${host}" "$@"
}

# node_host NODE  →  prints the host of DNS1 or DNS2 (kept apart from the node id, so an IPv6 literal is safe).
node_host() {
    case "$1" in
        DNS1) printf '%s' "${DNS1_HOST}" ;;
        DNS2) printf '%s' "${DNS2_HOST}" ;;
    esac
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
        if _ssh "$host" "sudo systemctl stop ${svc}" 2>/dev/null; then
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
        if _ssh "$host" "sudo systemctl start ${svc}" 2>/dev/null; then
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

# -----------------------------------------------------------------------------
# Cleanup trap — ensures services are restarted if the script is interrupted
# -----------------------------------------------------------------------------
_cleanup() {
    local rc=$?
    local stopped_node="" restart_failed=false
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
# Each node is a target: id and label are DNS1/DNS2, the same as on its events.
jabs_jobs() {
    jabs_enabled || return 0
    local args=(--job-id "${JOB_ID}" --job-name "${JOB_NAME}" --job-type DNS
        --target DNS1 DNS1 "${DNS1_HOST}:${SD_DEVICE}" "${BACKUP_BASE_DIR}/${DNS1_HOST}/"
        --target DNS2 DNS2 "${DNS2_HOST}:${SD_DEVICE}" "${BACKUP_BASE_DIR}/${DNS2_HOST}/")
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
# decile-based throttle here, unlike the other agents). Best-effort: a parse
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

    log_info "Starting SD card image — this will take a while ..."
    local imaging_failed=false
    local image_start_epoch
    image_start_epoch="$(date +%s)"

    _start_progress_heartbeat "${run_id}" "${host}" "${target_id}" "${target_label}" "${image_start_epoch}"

    if "$DRY_RUN"; then
        log_info "[DRY RUN] Would run: ssh ${SSH_USER}@${host} 'sudo dd if=${SD_DEVICE} bs=4M 2>/dev/null' | gzip > ${outfile}"
    else
        local tmp_file="${outfile}.tmp"
        local dd_ok=false
        # The image holds the node's whole disk: never readable by group or others, even briefly.
        local old_umask
        old_umask="$(umask)"
        umask 077
        if jabs_enabled; then
            if _ssh "$host" "sudo dd if=${SD_DEVICE} bs=4M status=progress" \
                    2> >(stdbuf -oL tr '\r' '\n' | watch_dd_progress "${run_id}" "${job_name}" "${target_id}") \
                    | gzip > "$tmp_file"; then
                dd_ok=true
            fi
            wait
        else
            if _ssh "$host" "sudo dd if=${SD_DEVICE} bs=4M 2>/dev/null" | gzip > "$tmp_file"; then
                dd_ok=true
            fi
        fi
        umask "$old_umask"
        if "$dd_ok"; then
            mv "$tmp_file" "$outfile"
            chmod 600 "$outfile"
            local size
            size=$(du -sh "$outfile" | cut -f1)
            log_info "Image saved: $(basename "$outfile") (${size})"
        else
            log_error "dd/gzip pipeline failed for ${host}"
            _note_error "dd/gzip pipeline failed for ${host}"
            rm -f "$tmp_file"
            imaging_failed=true
        fi
    fi

    _stop_progress_heartbeat

    local services_failed=false
    start_services "$host" || services_failed=true

    local duration=$(( $(date +%s) - image_start_epoch ))

    if "$imaging_failed"; then
        jabs_event --event-type "error" --status "failed" \
            --message "SD image failed: ${host}" --stage "Error" \
            --run-id "${run_id}" --job-name "${job_name}" --target-id "${target_id}" \
            --target-label "${target_label}" --backup-type "Image" \
            --duration-seconds "${duration}" \
            --error-message "dd/gzip pipeline failed for ${host}"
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
cleanup_old_images() {
    if (( IMAGE_RETENTION_DAYS == 0 )); then
        return 0
    fi

    log_info "--- Cleanup: removing images older than ${IMAGE_RETENTION_DAYS} days ---"

    local host node_name removed=0
    for node_name in DNS1 DNS2; do
        host="$(node_host "$node_name")"
        local dir="${BACKUP_BASE_DIR}/${host}"
        [[ -d "$dir" ]] || continue

        if "$DRY_RUN"; then
            local count
            count=$(find "$dir" -maxdepth 1 -name 'sd_image_*.img.gz' \
                -mtime "+${IMAGE_RETENTION_DAYS}" 2>/dev/null | wc -l)
            log_info "[DRY RUN] Would remove ${count} image(s) older than ${IMAGE_RETENTION_DAYS} days from ${dir}"
            continue
        fi

        local -a purged_names=()
        while IFS= read -r -d '' old_file; do
            log_info "Removing old image: ${old_file}"
            # Only an image that is really gone is reported as purged.
            if rm -f -- "$old_file"; then
                purged_names+=("$(basename "$old_file")")
                (( removed++ )) || true
            else
                log_error "Could not remove old image: ${old_file}"
            fi
        done < <(find "$dir" -maxdepth 1 -name 'sd_image_*.img.gz' \
                     -mtime "+${IMAGE_RETENTION_DAYS}" -print0 2>/dev/null)

        if (( ${#purged_names[@]} > 0 )); then
            # The target is the node (DNS1/DNS2), the same id its events carry.
            local -a purge_args=(--target-id "${node_name}")
            local name
            for name in "${purged_names[@]}"; do
                purge_args+=(--external-id "${name}")
            done
            jabs_purge "${purge_args[@]}" \
                --message "Removed ${#purged_names[@]} image(s) older than ${IMAGE_RETENTION_DAYS} days"
        fi
    done

    if (( removed > 0 )); then
        log_info "Removed ${removed} old image(s)"
    else
        "$DRY_RUN" || log_info "No old images to remove"
    fi

    # Scrub old run logs on the same schedule as the images they document.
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

Creates compressed SD card images of both HA DNS nodes via SSH, written to
the NAS. Services are stopped on each node before imaging (keepalived hands
the VIP to the peer for zero downtime) and restarted after.

Run from your workstation. Requires SSH key-based auth with passwordless
sudo for 'dd' and 'systemctl' on each node. See README for setup.

Options:
  --dry-run      Show what would be done without creating images
  --test-email   Send a test alert email using the EMAIL_* settings and exit
  --help         Show this help message

Configuration is read from dns_backup.conf in the same directory as this script.
Dashboard settings (JABS_DASHBOARD_URL, JABS_AGENT_KEY) and email credentials (JABS_SMTP_USERNAME/JABS_SMTP_PASSWORD) are read from .env.
Images are written to: ${BACKUP_BASE_DIR}/<node>/sd_image_<timestamp>.img.gz

To restore a node from an image:
  gunzip -c <image.img.gz> | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync
EOF
    exit 0
}

# -----------------------------------------------------------------------------
# Preflight checks
# -----------------------------------------------------------------------------
preflight_checks() {
    log_info "DNS1: ${DNS1_HOST}   DNS2: ${DNS2_HOST}"
    log_info "SSH user: ${SSH_USER}   SD device: ${SD_DEVICE}"
    log_info "Backup base: ${BACKUP_BASE_DIR}"

    if jabs_enabled; then
        command -v python3 &>/dev/null || die "JABS_DASHBOARD_URL is set but python3 is not installed"
        command -v stdbuf &>/dev/null || die "JABS_DASHBOARD_URL is set but stdbuf is not installed (required for progress reporting)"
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
    fi

    # SSH connectivity (BatchMode=yes ensures we fail fast if keys aren't set up)
    # Checked even during --dry-run so a bad host/IP is caught up front.
    local host node_name run_id
    for node_name in DNS1 DNS2; do
        host="$(node_host "$node_name")"
        if ! _ssh "$host" true 2>/dev/null; then
            run_id=""
            jabs_enabled && run_id="$(generate_uuid)"
            jabs_event --event-type "error" --stage "Error" --status "failed" \
                --run-id "${run_id}" --job-name "${JOB_NAME}" --target-id "${node_name}" \
                --backup-type "Image" --duration-seconds 0 \
                --message "${node_name} preflight SSH check failed (${host})" \
                --error-message "Cannot SSH to ${host} as ${SSH_USER} without a password prompt"
            die "Cannot SSH to ${host} as ${SSH_USER} without a password prompt.
  Set up SSH key authentication first:
    ssh-copy-id ${SSH_USER}@${host}
  Then ensure passwordless sudo for dd and systemctl on ${host}:
    echo '${SSH_USER} ALL=(ALL) NOPASSWD: /usr/bin/dd, /usr/bin/systemctl' | sudo tee /etc/sudoers.d/sd_image_backup"
        fi
        log_info "SSH OK: ${host}"
    done
}

# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------
main() {
    for arg in "$@"; do
        case "$arg" in
            --dry-run) DRY_RUN=true ;;
            --test-email) TEST_EMAIL=true ;;
            --help|-h) usage ;;
            *)
                log_error "Unknown argument: ${arg}. Use --help for usage."
                _EXIT_ALERT_DONE=true  # usage error, not a backup failure
                exit 1
                ;;
        esac
    done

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
    log_info "dns_backup.sh started"
    "$DRY_RUN" && log_info "(dry-run mode — no files will be written)"
    log_info "========================================================"

    local warning
    for warning in ${STARTUP_WARNINGS[@]+"${STARTUP_WARNINGS[@]}"}; do
        _log_write "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN ] ${warning}" "$LOG_FILE"
    done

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
    # version and host. Sent once per run regardless of whether either node
    # ends up imaging successfully. JOB_CRON (if set) is reported by
    # jabs_jobs below for the dashboard's "Next run" column.
    jabs_heartbeat
    jabs_jobs

    # One ID shared by both DNS1/DNS2 nodes imaged in this invocation,
    # distinct from each node's own run_id — lets the dashboard group both
    # nodes into a single "job run" and use its earliest start, not either
    # node's individually.
    JOB_RUN_ID="$(generate_uuid)"

    if image_node "$DNS1_HOST" "DNS1"; then
        log_info "Node ${DNS1_HOST}: image complete"
    else
        log_error "Node ${DNS1_HOST}: image FAILED"
        (( ERRORS++ )) || true
        _alert_node_failure "$DNS1_HOST" "DNS1"
    fi

    jabs_heartbeat

    if image_node "$DNS2_HOST" "DNS2"; then
        log_info "Node ${DNS2_HOST}: image complete"
    else
        log_error "Node ${DNS2_HOST}: image FAILED"
        (( ERRORS++ )) || true
        _alert_node_failure "$DNS2_HOST" "DNS2"
    fi

    cleanup_old_images

    jabs_heartbeat

    log_info "========================================================"
    if (( ERRORS == 0 )); then
        log_info "All SD image backups completed successfully"
        log_info "Log: ${LOG_FILE}"
        send_email_alert success "${JOB_NAME} completed" \
            "Both DNS nodes (${DNS1_HOST}, ${DNS2_HOST}) were imaged successfully."
    else
        log_warn "Completed with ${ERRORS} failure(s) — review log: ${LOG_FILE}"
    fi
    log_info "========================================================"

    _EXIT_ALERT_DONE=true  # per-node failures were already emailed above
    (( ERRORS == 0 ))
}

main "$@"

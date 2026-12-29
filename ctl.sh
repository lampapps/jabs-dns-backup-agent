#!/usr/bin/env bash
# jabs-dns-backup: the command for the JABS DNS Backup agent (run through /usr/local/bin/jabs-dns-backup, which
# re-runs it as root). Imaging itself is dns_backup.sh; this adds setup, checks, restore, logs, update and help.
#
#   jabs-dns-backup [run [--dry-run] | check | setup | sudoers | test-email | restore IMAGE DEVICE | logs [-f]
#                    | update | reset | version | help]
set -uo pipefail

# ---- this agent's identity -------------------------------------------------------------------------------
NAME=jabs-dns-backup
# ----------------------------------------------------------------------------------------------------------

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${APP_DIR}/dns_backup.sh"

if [[ -t 1 ]]; then
    BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; DIM=$'\033[2m'; RESET=$'\033[0m'
else
    BOLD=""; GREEN=""; YELLOW=""; RED=""; DIM=""; RESET=""
fi

say()  { printf '%s==>%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%swarning:%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
fail() { printf '%serror:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

have_tty() { ( : </dev/tty ) 2>/dev/null; }

# confirm QUESTION  →  succeeds with --yes (ASSUME_YES=1) or when the answer starts with y.
confirm() {
    [[ "${ASSUME_YES:-0}" == 1 ]] && return 0
    have_tty || fail "$1 needs a confirmation but there is no terminal; run again with --yes"
    local answer
    read -r -p "$1 [y/N] " answer </dev/tty
    [[ "$answer" == [yY]* ]]
}

require_root() {
    [[ $EUID -eq 0 ]] || fail "run as root: sudo ${NAME} $*"
}

# load_config  →  reads the settings by sourcing dns_backup.sh (which only defines functions and variables when
# sourced). Its exit trap is disarmed: nothing here is a backup run, so no alert email is wanted.
load_config() {
    # shellcheck source=dns_backup.sh
    source "$SCRIPT"
    _EXIT_ALERT_DONE=true
    build_ssh_opts
    local problems
    if ! problems="$(validate_config)"; then
        fail "invalid settings in dns_backup.conf: ${problems//$'\n'/; }"
    fi
}

# ---- setup ------------------------------------------------------------------------------------------------
# pin_host_key HOST  →  fetches HOST's SSH host keys, shows their fingerprints and, once confirmed, records them
# in KNOWN_HOSTS_FILE (replacing older ones). Host keys are never trusted on first use by the backup itself.
pin_host_key() {
    local host="$1" scan fingerprints
    if ssh-keygen -F "$host" -f "$KNOWN_HOSTS_FILE" >/dev/null 2>&1; then
        say "${host}: host key already pinned"
        return 0
    fi
    scan="$(ssh-keyscan -T 10 -t ed25519,ecdsa,rsa "$host" 2>/dev/null)"
    [[ -n "$scan" ]] || { warn "${host}: no answer on port 22; nothing pinned"; return 1; }
    fingerprints="$(ssh-keygen -lf - <<< "$scan" 2>/dev/null)"
    printf '%s\n%s\n' "Host keys offered by ${host}:" "$fingerprints"
    echo "Compare one with the node: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
    confirm "Pin these keys for ${host}?" || { warn "${host}: not pinned"; return 1; }
    ( umask 077; touch "$KNOWN_HOSTS_FILE" )
    ssh-keygen -R "$host" -f "$KNOWN_HOSTS_FILE" >/dev/null 2>&1
    rm -f "${KNOWN_HOSTS_FILE}.old"
    printf '%s\n' "$scan" >> "$KNOWN_HOSTS_FILE"
}

# install_node_files HOST  →  copies the sudoers file (and, unless QUIESCE_NODE=false, the read-only helper) to HOST,
# validates the sudoers file there with visudo and installs both. It asks for the node user's sudo password on the
# terminal.
install_node_files() {
    local host="$1" tmp remote="/tmp/${NAME}.sudoers.$$" helper="/tmp/${NAME}.quiesce.$$" opt interactive=() steps ok=1
    for opt in "${SSH_OPTS[@]}"; do
        [[ "$opt" == BatchMode=yes ]] && opt=BatchMode=no
        interactive+=("$opt")
    done
    tmp="$(mktemp)"
    print_sudoers > "$tmp"
    steps="visudo -cf ${remote} && install -m 440 -o root -g root ${remote} /etc/sudoers.d/${NAME}"
    scp "${SSH_OPTS[@]}" -q "$tmp" "${SSH_USER}@${host}:${remote}" || ok=0
    if [[ "$QUIESCE_NODE" == true ]]; then
        steps+=" && install -m 755 -o root -g root ${helper} ${REMOTE_QUIESCE}"
        scp "${SSH_OPTS[@]}" -q "$QUIESCE_HELPER" "${SSH_USER}@${host}:${helper}" || ok=0
    fi
    if (( ok )) && ssh "${interactive[@]}" -t "${SSH_USER}@${host}" "sudo sh -c '${steps}'; rm -f ${remote} ${helper}"; then
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

cmd_setup() {
    require_root setup "$@"
    ASSUME_YES=0
    [[ "${1:-}" == --yes ]] && ASSUME_YES=1
    load_config
    local pub="${SSH_KEY}.pub" host
    say "Settings: nodes ${NODE_HOSTS[*]}, user ${SSH_USER}"

    if [[ ! -f "$SSH_KEY" ]]; then
        say "Creating the SSH key ${SSH_KEY} (used only for these nodes)"
        ( umask 077; mkdir -p "$(dirname "$SSH_KEY")" "$STATE_DIR" )
        ssh-keygen -q -t ed25519 -N "" -C "${NAME}@$(hostname)" -f "$SSH_KEY" || fail "ssh-keygen failed"
        build_ssh_opts
    else
        say "SSH key ${SSH_KEY} exists"
    fi

    for host in "${NODE_HOSTS[@]}"; do
        echo
        say "Node ${host}"
        pin_host_key "$host" || continue
        if _ssh "$host" true 2>/dev/null; then
            say "${host}: key login works"
        else
            say "${host}: installing the key (asks for ${SSH_USER}'s password once)"
            ssh-copy-id -i "$pub" -o "UserKnownHostsFile=${KNOWN_HOSTS_FILE}" -o StrictHostKeyChecking=yes \
                "${SSH_USER}@${host}" || { warn "${host}: could not install the key"; continue; }
        fi
        local sudo_ok=1 helper_ok=1 helper_note=""
        [[ "$QUIESCE_NODE" == true ]] && helper_note=" and ${REMOTE_QUIESCE}"
        node_sudo_missing "$host" >/dev/null || sudo_ok=0
        [[ "$QUIESCE_NODE" != true || "$(node_helper_state "$host")" == current ]] || helper_ok=0
        if (( sudo_ok && helper_ok )); then
            say "${host}: sudo rule${helper_note:+ and read-only helper} in place"
        else
            (( sudo_ok )) || say "${host}: the sudo rule is missing or incomplete"
            (( helper_ok )) || say "${host}: the read-only helper ${REMOTE_QUIESCE} is missing or outdated"
            if confirm "Install /etc/sudoers.d/${NAME}${helper_note} on ${host}?"; then
                install_node_files "$host" || warn "${host}: could not install it; use: ${NAME} sudoers (see docs/security.md)"
            fi
        fi
    done

    echo
    say "Checking everything"
    exec "$SCRIPT" --check
}

# ---- restore ----------------------------------------------------------------------------------------------
# device_in_use DEVICE  →  prints why DEVICE must not be written (not a whole disk, mounted, or holds /), or nothing.
device_in_use() {
    local dev="$1" type root pk
    type="$(lsblk -ndo TYPE "$dev" 2>/dev/null)"
    [[ "$type" == disk ]] || { echo "${dev} is not a whole disk (type '${type:-unknown}')"; return 0; }
    if lsblk -nro MOUNTPOINTS "$dev" 2>/dev/null | grep -q .; then
        echo "${dev} or one of its partitions is mounted"
        return 0
    fi
    root="$(findmnt -no SOURCE / 2>/dev/null)"
    pk="$(lsblk -no PKNAME "$root" 2>/dev/null | head -n 1)"
    if [[ -n "$pk" && "/dev/${pk}" == "$dev" ]] || [[ "$root" == "$dev" ]]; then
        echo "${dev} holds the root filesystem of this machine"
    fi
}

cmd_restore() {
    local image="" device="" dry=false arg
    ASSUME_YES=0
    for arg in "$@"; do
        case "$arg" in
            --yes) ASSUME_YES=1 ;;
            --dry-run) dry=true ;;
            -*) fail "unknown option ${arg}" ;;
            *) if [[ -z "$image" ]]; then image="$arg"; elif [[ -z "$device" ]]; then device="$arg"; else fail "too many arguments"; fi ;;
        esac
    done
    [[ -n "$image" && -n "$device" ]] || fail "usage: ${NAME} restore IMAGE.img.gz DEVICE [--yes] [--dry-run]   (DEVICE: the SD card, e.g. /dev/sdb)"
    require_root restore "$@"
    [[ -f "$image" ]] || fail "no such image: ${image}"
    [[ -b "$device" ]] || fail "${device} is not a block device"

    local reason
    reason="$(device_in_use "$device")"
    [[ -z "$reason" ]] || fail "refusing to write ${device}: ${reason}"

    local sidecar="${image}.sha256" bytes size
    if [[ -f "$sidecar" ]]; then
        say "Checking the checksum"
        ( cd "$(dirname "$image")" && sha256sum --status -c "$(basename "$sidecar")" ) \
            || fail "the checksum does not match: the image is damaged"
    else
        warn "no ${sidecar}; the checksum is not checked"
    fi
    say "Reading the image to measure it"
    bytes="$(gzip -dc -- "$image" | wc -c)" || fail "the image is not a valid gzip stream"
    size="$(blockdev --getsize64 "$device" 2>/dev/null || echo 0)"
    (( bytes > 0 )) || fail "the image is empty"
    (( size == 0 || bytes <= size )) || fail "the image holds ${bytes} bytes but ${device} only ${size}"

    echo
    lsblk -o NAME,SIZE,MODEL,TRAN "$device" 2>/dev/null
    echo "Image: ${image} (${bytes} bytes uncompressed)"
    if "$dry"; then
        say "[dry run] would write the image to ${device}"
        return 0
    fi
    if [[ "${ASSUME_YES}" != 1 ]]; then
        have_tty || fail "no terminal to confirm on; use --yes"
        local typed
        read -r -p "Everything on ${device} will be erased. Type the device path to continue: " typed </dev/tty
        [[ "$typed" == "$device" ]] || fail "not confirmed"
    fi
    say "Writing ${device} ..."
    gzip -dc -- "$image" | dd of="$device" bs=4M conv=fsync status=progress || fail "writing failed; the card is not usable"
    sync
    say "Done. Put the card back into the node."
}

# ---- other commands -----------------------------------------------------------------------------------------
cmd_logs() {
    local newest
    newest="$(find "${APP_DIR}/logs" -maxdepth 1 -name 'sd_image_backup_*.log' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)"
    [[ -n "$newest" ]] || fail "no logs yet in ${APP_DIR}/logs"
    echo "${DIM}${newest}${RESET}"
    if [[ "${1:-}" == -f ]]; then exec tail -n 50 -f "$newest"; fi
    tail -n 100 "$newest"
}

cmd_reset() {
    require_root reset "$@"
    ASSUME_YES=0
    [[ "${1:-}" == --yes ]] && ASSUME_YES=1
    echo "This removes ${APP_DIR}/state: the dashboard job id (the job starts a new history), the pinned host keys,"
    echo "the SSH key and the run lock. Settings, .env, logs and images stay."
    confirm "Remove it?" || fail "not confirmed"
    rm -rf -- "${APP_DIR}/state"
    say "State removed. Run: ${NAME} setup"
}

cmd_help() {
    cat <<EOF
${BOLD}${NAME}${RESET} $(tr -d '[:space:]' < "${APP_DIR}/VERSION" 2>/dev/null) — images the SD cards of the DNS nodes to the NAS

Commands (run as root; the command asks sudo for it):
  ${NAME} setup                  SSH key, pinned host keys and the nodes' sudo rule, then a check
  ${NAME} check                  read-only report on settings, NAS, nodes, sudo, dashboard and cron
  ${NAME} run [--dry-run]        image the nodes now (cron runs this)
  ${NAME} sudoers                print the sudoers.d file the nodes need
  ${NAME} test-email             send a test alert email
  ${NAME} restore IMAGE DEVICE   write an image back to an SD card in this machine
  ${NAME} logs [-f]              show (or follow) the newest run log
  ${NAME} update [--check]       move to the newest release tag (only when you run it)
  ${NAME} reset                  forget the local state (job id, host keys, SSH key)
  ${NAME} version

Copy and paste:
  sudo nano ${APP_DIR}/dns_backup.conf
  sudo nano ${APP_DIR}/.env
  sudo ${NAME} setup
  sudo ${NAME} run --dry-run
  sudo ${APP_DIR}/deploy/install.sh --schedule "0 1 * * 2"
  sudo ${NAME} restore /path/to/sd_image_YYYYMMDD_HHMMSS.img.gz /dev/sdX
  ls ${APP_DIR}/logs
EOF
}

main() {
    local cmd="${1:-help}"
    [[ $# -gt 0 ]] && shift
    case "$cmd" in
        run) require_root run; exec "$SCRIPT" "$@" ;;
        check) require_root check; exec "$SCRIPT" --check ;;
        test-email) require_root test-email; exec "$SCRIPT" --test-email ;;
        sudoers) exec "$SCRIPT" --print-sudoers ;;
        setup) cmd_setup "$@" ;;
        restore) cmd_restore "$@" ;;
        logs) cmd_logs "$@" ;;
        update) require_root update; exec "${APP_DIR}/deploy/update.sh" "$@" ;;
        reset) cmd_reset "$@" ;;
        version|--version|-V) tr -d '[:space:]' < "${APP_DIR}/VERSION"; echo ;;
        help|--help|-h) cmd_help ;;
        *) echo "unknown command: ${cmd}" >&2; cmd_help >&2; exit 2 ;;
    esac
}

# Run only when executed, so tests can source the functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi

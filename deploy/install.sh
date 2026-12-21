#!/usr/bin/env bash
# Installs the command NAME in /usr/local/bin (a wrapper that runs ctl.sh as root, through sudo when you are not) and,
# with --schedule, the cron entry that runs the backup. Safe to run again at any time (an update does it when
# deploy/ changed, without touching the schedule).
#
#   sudo deploy/install.sh [--schedule "0 1 * * 2"] [--no-schedule] [--bin-dir DIR] [--cron-dir DIR]
#   sudo deploy/install.sh --uninstall [--bin-dir DIR] [--cron-dir DIR]
# Preview without touching the system:   deploy/install.sh --render-only DIR [--schedule "0 1 * * 2"]
#
# Cron does the scheduling, as root (the agent reads nothing but the nodes' SD cards over SSH and writes the NAS,
# so no account of its own is needed). Without --schedule an existing cron entry is left as it is.
# --no-schedule removes the entry. --uninstall removes the command and the entry; the directory, settings, .env,
# state, logs and images stay.
# Pass --bin-dir or --cron-dir to install somewhere else (then root is not required; for tests).
set -euo pipefail

# ---- this component's identity ---------------------------------------------------------------------------
NAME=jabs-dns-backup
# ----------------------------------------------------------------------------------------------------------

APP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

SCHEDULE=""
REMOVE_SCHEDULE=0
UNINSTALL=0
RENDER_ONLY=""
BIN_DIR=/usr/local/bin
CRON_DIR=/etc/cron.d
CUSTOM=0

usage() {
    echo "Usage: sudo $0 [--schedule \"M H DOM MON DOW\"] [--no-schedule] [--bin-dir DIR] [--cron-dir DIR]   |   sudo $0 --uninstall   |   $0 --render-only DIR" >&2
    exit 2
}

while (($#)); do
    case "$1" in
        --schedule) [[ $# -ge 2 ]] || usage; SCHEDULE=$2; shift 2 ;;
        --no-schedule) REMOVE_SCHEDULE=1; shift ;;
        --bin-dir) [[ $# -ge 2 ]] || usage; BIN_DIR=$2; CUSTOM=1; shift 2 ;;
        --cron-dir) [[ $# -ge 2 ]] || usage; CRON_DIR=$2; CUSTOM=1; shift 2 ;;
        --uninstall) UNINSTALL=1; shift ;;
        --render-only) [[ $# -ge 2 ]] || usage; RENDER_ONLY=$2; shift 2 ;;
        *) usage ;;
    esac
done

die() { echo "error: $*" >&2; exit 1; }

[[ $APP_DIR =~ ^/[A-Za-z0-9_./-]+$ ]] || die "app directory path has unsupported characters: $APP_DIR"
[[ $BIN_DIR =~ ^/[A-Za-z0-9_./-]*$ ]] || die "unsupported characters in --bin-dir"
[[ $CRON_DIR =~ ^/[A-Za-z0-9_./-]*$ ]] || die "unsupported characters in --cron-dir"
if [[ -n $SCHEDULE ]]; then
    ((REMOVE_SCHEDULE)) && die "--schedule and --no-schedule contradict each other"
    [[ $SCHEDULE =~ ^[0-9*/,-]+(\ +[0-9*/,-]+){4}$ ]] || die "--schedule must be five cron fields of digits and * / , - (for example \"0 1 * * 2\")"
    SCHEDULE=$(echo "$SCHEDULE" | tr -s ' ')
    python3 "$APP_DIR/cron_next.py" "$SCHEDULE" >/dev/null || die "--schedule is not a valid cron expression: $SCHEDULE"
fi
if ((UNINSTALL)) && { [[ -n $SCHEDULE ]] || ((REMOVE_SCHEDULE)); }; then
    die "--uninstall takes no schedule option"
fi

COMMAND_PATH="$BIN_DIR/$NAME"
CRON_FILE="$CRON_DIR/$NAME"

render_wrapper() {  # render_wrapper DEST
    sed -e "s|@APP_DIR@|$APP_DIR|g" -e "s|@COMMAND@|$COMMAND_PATH|g" "$APP_DIR/deploy/command.sh" > "$1"
    chmod 755 "$1"
}

render_cron() {  # render_cron DEST
    cat > "$1" <<EOF
# JABS DNS Backup: images the DNS nodes (written by $APP_DIR/deploy/install.sh --schedule; edit the schedule there).
# Keep JOB_CRON in $APP_DIR/dns_backup.conf the same, so the dashboard shows the right schedule.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$SCHEDULE root $COMMAND_PATH run
EOF
    chmod 644 "$1"
}

if [[ -n $RENDER_ONLY ]]; then
    mkdir -p "$RENDER_ONLY"
    render_wrapper "$RENDER_ONLY/$NAME"
    [[ -z $SCHEDULE ]] || render_cron "$RENDER_ONLY/cron.$NAME"
    echo "rendered into $RENDER_ONLY"
    exit 0
fi

((CUSTOM)) || [[ $EUID -eq 0 ]] || die "run as root: sudo $0 ..."

if ((UNINSTALL)); then
    rm -f "$COMMAND_PATH" "$CRON_FILE"
    echo "Removed $COMMAND_PATH and $CRON_FILE. $APP_DIR, its settings, state, logs and the images stay."
    exit 0
fi

mkdir -p "$BIN_DIR"
render_wrapper "$COMMAND_PATH"
echo "Installed the command $COMMAND_PATH"

# Secrets and the pinned host keys must stay private, whatever umask put the files there.
for file in dns_backup.conf .env; do
    [[ ! -f $APP_DIR/$file ]] || chmod 600 "$APP_DIR/$file"
done
[[ ! -d $APP_DIR/state ]] || chmod -R go-rwx "$APP_DIR/state"

if [[ -n $SCHEDULE ]]; then
    mkdir -p "$CRON_DIR"
    render_cron "$CRON_FILE"
    echo "Installed the cron entry $CRON_FILE: $SCHEDULE"
    echo "Set JOB_CRON=\"$SCHEDULE\" in $APP_DIR/dns_backup.conf so the dashboard shows it."
elif ((REMOVE_SCHEDULE)); then
    rm -f "$CRON_FILE"
    echo "Removed the cron entry $CRON_FILE"
elif [[ -f $CRON_FILE ]]; then
    echo "The cron entry $CRON_FILE is unchanged."
else
    echo "No schedule yet. Add one with: sudo $APP_DIR/deploy/install.sh --schedule \"0 1 * * 2\""
fi

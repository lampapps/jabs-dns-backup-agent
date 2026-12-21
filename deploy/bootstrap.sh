#!/usr/bin/env bash
# One-command install of the JABS DNS Backup agent on a workstation: prerequisites, a clone at the latest release
# tag, the settings files and the command. Run as root, safe to re-run.
#
#   sudo bash bootstrap.sh [--dir DIR] [--ref TAG] [--schedule "0 1 * * 2"] [--yes] [--no-deps] [--dry-run]
#
# The agent runs as root, from cron (it needs an SSH key, the NAS and nothing else), so no account is created.
# It never images anything: until you run `jabs-dns-backup setup` and give it a schedule, nothing happens.
# To reuse this script for another JABS component, change only the block below.
set -euo pipefail

# ---- this agent's identity -------------------------------------------------------------------------------
NAME=jabs-dns-backup
REPO_URL=https://github.com/lampapps/jabs-dns-backup-agent.git
# command:apt package (a command that is already present is not installed again)
REQUIRED_TOOLS=(git:git ssh:openssh-client ssh-keyscan:openssh-client gzip:gzip sha256sum:coreutils
    flock:util-linux python3:python3 bc:bc stdbuf:coreutils)
# ----------------------------------------------------------------------------------------------------------

DIR=""
REF=""
SCHEDULE=""
YES=0
DEPS=1
DRY=0

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

usage() {
    echo "Usage: sudo bash bootstrap.sh [--dir DIR] [--ref TAG] [--schedule \"M H DOM MON DOW\"] [--yes] [--no-deps] [--dry-run]" >&2
    exit 2
}

while (($#)); do
    case "$1" in
        --dir) [[ $# -ge 2 ]] || usage; DIR=$2; shift 2 ;;
        --ref) [[ $# -ge 2 ]] || usage; REF=$2; shift 2 ;;
        --schedule) [[ $# -ge 2 ]] || usage; SCHEDULE=$2; shift 2 ;;
        --yes) YES=1; shift ;;
        --no-deps) DEPS=0; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) usage ;;
        *) usage ;;
    esac
done

DIR=${DIR:-/opt/$NAME}
[[ $DIR =~ ^/[A-Za-z0-9_./-]*[A-Za-z0-9_-]$ ]] || die "--dir must be an absolute path of letters, digits and _ . / -"
[[ -z $REF || $REF =~ ^[A-Za-z0-9._/-]+$ ]] || die "unsupported characters in --ref"
[[ -z $SCHEDULE || $SCHEDULE =~ ^[0-9*/,-]+(\ +[0-9*/,-]+){4}$ ]] || die "--schedule must be five cron fields, for example \"0 1 * * 2\""
((DRY)) || [[ $EUID -eq 0 ]] || die "run as root: sudo bash $0 ..."
cd /

run() {  # run a command, or only show it with --dry-run
    if ((DRY)); then echo "+ $*"; else "$@"; fi
}

have_tty() { ( : </dev/tty ) 2>/dev/null; }

confirm() {  # confirm QUESTION: yes with --yes, else ask on the terminal
    ((YES)) && return 0
    have_tty || die "$1 needs a confirmation but there is no terminal; run again with --yes"
    local answer
    read -r -p "$1 [y/N] " answer </dev/tty
    [[ $answer == [yY]* ]]
}

ensure_dependencies() {
    local packages=() entry tool package
    for entry in "${REQUIRED_TOOLS[@]}"; do
        tool=${entry%%:*}
        package=${entry#*:}
        command -v "$tool" >/dev/null 2>&1 && continue
        [[ " ${packages[*]:-} " == *" $package "* ]] || packages+=("$package")
    done
    ((${#packages[@]})) || { say "prerequisites present"; return; }
    command -v apt-get >/dev/null 2>&1 \
        || die "missing: ${packages[*]}. Install them with your package manager and run this again."
    say "missing prerequisites: ${packages[*]}"
    if ((DRY)); then echo "+ apt-get install -y ${packages[*]}"; return; fi
    confirm "Install ${packages[*]} with apt-get?" || die "prerequisites are required"
    apt-get update -qq
    apt-get install -y "${packages[@]}"
}

latest_tag() {
    git ls-remote --tags --refs "$REPO_URL" 'v*' 2>/dev/null | sed 's|.*refs/tags/||' \
        | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1
}

ensure_clone() {
    if [[ -d $DIR/.git ]]; then
        say "$DIR is already a clone; to move to a newer release run: $NAME update"
        return
    fi
    if [[ -e $DIR ]] && [[ -n $(ls -A "$DIR" 2>/dev/null) ]]; then
        die "$DIR exists and is not empty; choose another --dir"
    fi
    local ref=$REF
    if [[ -z $ref ]] && command -v git >/dev/null 2>&1; then
        ref=$(latest_tag || true)
        [[ -n $ref ]] || { echo "warning: no release tag found at $REPO_URL; using the main branch" >&2; ref=main; }
    fi
    ref=${ref:-"<latest release tag>"}
    say "cloning $REPO_URL ($ref) into $DIR"
    run git -c advice.detachedHead=false clone --quiet --branch "$ref" "$REPO_URL" "$DIR"
}

create_settings() {  # a settings file the user edits is created from its example, private, and never replaced
    local example=$1 target=$2
    if [[ -e $DIR/$target ]]; then
        say "$target exists"
    elif ((DRY)); then
        echo "+ install -m 600 $DIR/$example $DIR/$target"
    else
        install -m 600 "$DIR/$example" "$DIR/$target"
        say "created $DIR/$target"
    fi
}

((DEPS)) && ensure_dependencies
ensure_clone
create_settings dns_backup.conf.example dns_backup.conf
create_settings .env.example .env
if ((DRY)); then echo "+ mkdir -p -m 700 $DIR/state $DIR/logs"; else mkdir -p -m 700 "$DIR/state"; mkdir -p "$DIR/logs"; fi

say "installing the command /usr/local/bin/$NAME"
if [[ -n $SCHEDULE ]]; then
    run "$DIR/deploy/install.sh" --schedule "$SCHEDULE"
else
    run "$DIR/deploy/install.sh"
fi

cat <<EOF

Done. Next:
  1. Edit $DIR/dns_backup.conf: the nodes (DNS1_HOST, DNS2_HOST or NODES), SSH_USER, NAS_MOUNT and BACKUP_BASE_DIR.
     Edit $DIR/.env for the dashboard URL and key and the SMTP login (both optional).
  2. Set up SSH and the nodes' sudo rule:   sudo $NAME setup
  3. Try it without writing images:         sudo $NAME run --dry-run
  4. Schedule it:                           sudo $DIR/deploy/install.sh --schedule "0 1 * * 2"$( [[ -z $SCHEDULE ]] || echo "   (done)" )
     and set JOB_CRON to the same in dns_backup.conf.
Everything is listed by:  $NAME help
Later, to move to a newer release:  sudo $NAME update
EOF

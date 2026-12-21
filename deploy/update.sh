#!/usr/bin/env bash
# Moves this install to a release tag (vMAJOR.MINOR.PATCH): the newest, or the one given. Only when you run it
# (`jabs-dns-backup update`); nothing updates unattended.
#
#   sudo deploy/update.sh [--check] [--force] [TAG]
#
# --check  only reports the installed and the newest version.
# It refuses: tracked files with local changes; a branch instead of a release (without --force); a run in progress
# (without --force); a tag whose commit differs from the one seen before (state/seen_tags), which also means
# a tag that was moved at origin. Tags are fetched without --force, so git itself refuses to replace one.
# After the checkout it checks the scripts and reinstalls the command when deploy/ changed; if that fails the
# previous version is put back. dns_backup.conf, .env, state/, logs/ and the images are never touched.
# JABS_DNS_TEST=1 skips the root check (for tests).
set -euo pipefail

APP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SEEN_FILE="$APP_DIR/state/seen_tags"
LOCK_FILE="$APP_DIR/state/lock"
TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$'

CHECK=0
FORCE=0
TARGET=""

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

git_() { git -C "$APP_DIR" "$@"; }

installed_version() { tr -d '[:space:]' < "$APP_DIR/VERSION"; }

newest_tag() {  # newest_tag  →  the newest release tag at origin
    git_ ls-remote --tags --refs origin 'v*' | sed 's|.*refs/tags/||' | grep -E "$TAG_PATTERN" | sort -V | tail -n 1
}

# check_seen TAG COMMIT  →  fails when TAG was seen before at another commit; records it otherwise.
check_seen() {
    local tag=$1 commit=$2 seen
    seen=$(awk -v t="$tag" '$1 == t {print $2; exit}' "$SEEN_FILE" 2>/dev/null || true)
    if [[ -n $seen && $seen != "$commit" ]]; then
        die "release $tag now points at $commit but was seen at $seen: refusing it (a moved tag). Look at the repository before going on."
    fi
    if [[ -z $seen ]]; then
        ( umask 077; mkdir -p "$APP_DIR/state"; echo "$tag $commit" >> "$SEEN_FILE" )
    fi
}

verify_install() {  # the scripts at the current checkout must at least parse and answer --help
    local file
    for file in dns_backup.sh ctl.sh deploy/install.sh; do
        bash -n "$APP_DIR/$file" || return 1
    done
    "$APP_DIR/dns_backup.sh" --help >/dev/null || return 1
}

refresh() {  # refresh OLD_COMMIT  →  checks the new checkout and reinstalls the command when deploy/ changed
    local old=$1
    verify_install || return 1
    if [[ -n $(git_ diff --name-only "$old" HEAD -- deploy) ]]; then
        say "deploy/ changed: reinstalling the command"
        "$APP_DIR/deploy/install.sh" || return 1
    fi
}

main() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --check) CHECK=1 ;;
            --force) FORCE=1 ;;
            -h|--help) sed -n '2,14p' "${BASH_SOURCE[0]}"; exit 0 ;;
            -*) die "unknown option $arg" ;;
            *) [[ -z $TARGET ]] || die "only one tag"; TARGET=$arg ;;
        esac
    done
    [[ -z $TARGET || $TARGET =~ $TAG_PATTERN ]] || die "'$TARGET' is not a release tag (vMAJOR.MINOR.PATCH)"
    [[ -d $APP_DIR/.git ]] || die "$APP_DIR is not a git clone, so it cannot update itself"
    command -v git >/dev/null || die "git is not installed"
    export GIT_TERMINAL_PROMPT=0

    local latest
    latest=$(newest_tag) || die "cannot reach the repository"
    [[ -n $latest ]] || die "the repository has no release tags (vMAJOR.MINOR.PATCH)"
    local tag=${TARGET:-$latest} version
    version=$(installed_version)
    if ((CHECK)); then
        echo "installed: $version   newest release: $latest"
        exit 0
    fi

    ((FORCE)) || [[ ${JABS_DNS_TEST:-0} == 1 || $EUID -eq 0 ]] || die "run as root: sudo jabs-dns-backup update"
    [[ -z $(git_ status --porcelain --untracked-files=no) ]] \
        || die "tracked files have local changes (see 'git status'); commit, revert or stash them first"
    local branch
    branch=$(git_ symbolic-ref -q --short HEAD || true)
    if [[ -n $branch ]] && ((! FORCE)); then
        die "this clone is on branch '$branch', which looks like a development copy; installs follow release tags. Use --force to switch it to a release anyway"
    fi

    # A cron run takes this lock; holding it keeps one from starting while the files change.
    mkdir -p "$APP_DIR/state"
    exec 9>>"$LOCK_FILE"
    if ! flock -n 9; then
        ((FORCE)) || die "a backup run is in progress; update when it finishes, or use --force"
    fi

    say "Fetching releases ..."
    git_ fetch --tags --quiet origin || die "fetching failed (a release tag that changed at origin is refused too)"
    local new old
    new=$(git_ rev-parse --verify --quiet "refs/tags/${tag}^{commit}") || die "release $tag does not exist"
    old=$(git_ rev-parse HEAD)
    check_seen "$tag" "$new"
    if [[ $new == "$old" ]]; then
        say "Already at $tag."
        exit 0
    fi

    local log
    log=$(git_ log --oneline "$old..$new" || true)
    say "Updating $version -> $tag${log:+:}"
    [[ -z $log ]] || echo "$log"
    git_ -c advice.detachedHead=false checkout --detach --quiet "$new"
    if ! refresh "$old"; then
        echo "Update failed, going back to ${old:0:8}" >&2
        git_ -c advice.detachedHead=false checkout --detach --quiet "$old"
        "$APP_DIR/deploy/install.sh" >/dev/null 2>&1 || true
        die "the update was undone; nothing changed"
    fi
    say "Now at $tag."
}

main "$@"
exit $?

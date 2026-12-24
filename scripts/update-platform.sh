#!/usr/bin/env bash
#
# Update the LacyLights platform (the lacylights-rpi scripts and nginx config)
# from a release on the distribution server.
#
# Usage: update-platform.sh [version|latest]    (needs root)
# For setup/06-nginx-setup.sh and scripts/deploy.sh:
#   update-platform.sh list-files <checkout>     "<SHA-256>  <installed path>"
#   update-platform.sh record-version <version>  (needs root, reads that list)
#
# Nothing installed is touched until the download has passed its checksum and
# every file in it has been checked. An nginx file that was edited by hand is
# left alone, and a new one that nginx rejects is put back. A change to nginx
# is recorded in a state file until it has been tested, so a run that was cut
# off (signal, reboot, power loss) is undone by the next one.
#
# This script replaces itself while it runs. That is safe because every file is
# installed by rename, so bash keeps reading the old one.
#
# Sourcing it only defines the functions (tests/update-platform-test.sh).

set -euo pipefail

# Fixed on purpose: this runs as root, so no path or URL comes from the
# environment. The tests rewrite these lines in a copy of the script.
LACYLIGHTS_ROOT="/opt/lacylights"
NGINX_DIR="/etc/nginx"
TMP_BASE="/tmp"
DIST_BASE_URL="https://dist.lacylights.com/releases/rpi"

PLATFORM_DIR="$LACYLIGHTS_ROOT/platform"
SCRIPTS_DIR="$LACYLIGHTS_ROOT/scripts"
VERSION_FILE="$PLATFORM_DIR/.lacylights-version"
NOTICE_FILE="$PLATFORM_DIR/notice"
LOCK_FILE="$PLATFORM_DIR/.lock"
# Present while an nginx change is unfinished:
# "<backup stamp> <site>=<SHA-256 of the file being installed>..."
STATE_FILE="$PLATFORM_DIR/nginx-change"
STATE_PATTERN='^[0-9]{8}_[0-9]{6}( (lacylights|lacylights-captive)=[0-9a-f]{64}){1,2}$'

# The same pattern as run-update.sh
VERSION_PATTERN='^v?[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?(\+[a-zA-Z0-9.-]+)?$'
SUPPORT_MARKER="# supports: lacylights-rpi"
EDITED_NOTICE="nginx config was edited by hand and was not updated; see docs/TROUBLESHOOTING.md"

# What an update installs
NGINX_SITES=(lacylights lacylights-captive)
CORE_SCRIPTS=(update-platform.sh update-repos.sh update-repos-wrapper.sh self-update.sh)
# Replaced only where the Pi already has them
OPTIONAL_SCRIPTS=(wifi-mode-check.sh gpio-button-monitor.sh)
LAST_SCRIPT=run-update.sh # installed last: it holds the support marker

# Set by main and the functions it calls
WORK_DIR=""
TEMP_FILE=""
TARGET_VERSION=""
NOTICE=""
RECOVERED=false

# Neither may stop anything: the terminal or the reader of a pipe can be gone,
# and a rollback must still happen.
say() { echo "platform update: $1" || true; }
error() { echo "platform update ERROR: $1" >&2 || true; }

require_root() { [ "$(id -u)" -eq 0 ]; }

# take_lock: only one platform update at a time. The lock is held until exit.
take_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    exec 9>"$LOCK_FILE" || return 1
    if ! flock -n 9; then
        error "another platform update is already running"
        return 1
    fi
}

sha256_of() {
    local out
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum "$1") || return 1
    else
        out=$(shasum -a 256 "$1") || return 1
    fi
    echo "${out%% *}"
}

# json_field <file> <key>: print a top-level string value, or nothing.
json_field() {
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg key "$2" '.[$key] // empty' "$1"
    else
        # -I: nothing is imported from the current folder
        python3 -I -c 'import json, sys
with open(sys.argv[1]) as f:
    value = json.load(f).get(sys.argv[2])
if value is not None:
    print(value)' "$1" "$2"
    fi
}

# download <url> <file>
download() {
    curl -fsSL --proto '=https' --connect-timeout 20 --max-time 60 -o "$2" "$1"
}

# resolve_version <version|latest>: fetch the release metadata into
# $WORK_DIR/metadata.json and set TARGET_VERSION (with a "v").
resolve_version() {
    local requested="$1" name url version
    name="latest"
    [ "$requested" = "latest" ] || name="${requested#v}"
    url="$DIST_BASE_URL/$name.json"

    if ! download "$url" "$WORK_DIR/metadata.json"; then
        error "could not fetch release metadata from $url"
        return 1
    fi
    version=$(json_field "$WORK_DIR/metadata.json" version) || version=""
    version="${version#v}"
    if [[ ! "$version" =~ $VERSION_PATTERN ]]; then
        error "release metadata from $url has no valid version"
        return 1
    fi
    if [ "$requested" != "latest" ] && [ "$version" != "$name" ]; then
        error "release metadata from $url is for version '$version'"
        return 1
    fi
    TARGET_VERSION="v$version"
}

# fetch_package: download the release named by the metadata, verify it and
# unpack it into $WORK_DIR/pkg.
fetch_package() {
    local url expected actual archive="$WORK_DIR/package.tar.gz"
    url=$(json_field "$WORK_DIR/metadata.json" url) || url=""
    expected=$(json_field "$WORK_DIR/metadata.json" sha256) || expected=""
    if [ -z "$url" ]; then
        error "release metadata has no download URL"
        return 1
    fi
    if [ -z "$expected" ]; then
        error "release metadata has no SHA-256, refusing to install"
        return 1
    fi

    say "downloading $TARGET_VERSION"
    if ! download "$url" "$archive"; then
        error "could not download $url"
        return 1
    fi
    actual=$(sha256_of "$archive") || actual=""
    if [ "$actual" != "$expected" ]; then
        error "SHA-256 checksum mismatch (expected $expected, got ${actual:-nothing})"
        return 1
    fi

    if ! mkdir "$WORK_DIR/pkg" || ! tar --no-same-owner -xzf "$archive" -C "$WORK_DIR/pkg"; then
        error "could not unpack the release archive"
        return 1
    fi
}

# plain_file <dir> <relative path>: a regular file, with no symlink anywhere
# on the way from <dir>.
plain_file() {
    local path="$1" part IFS=/
    for part in $2; do
        path="$path/$part"
        [ ! -L "$path" ] || return 1
    done
    [ -f "$path" ]
}

# validate_package <dir>: check everything the update will read.
validate_package() {
    local pkg="$1" rel version=""

    for rel in VERSION \
        scripts/update-platform.sh scripts/update-repos.sh scripts/update-repos-wrapper.sh \
        scripts/self-update.sh scripts/run-update.sh \
        config/nginx/sites-available/lacylights config/nginx/shipped.sha256; do
        if ! plain_file "$pkg" "$rel"; then
            error "release $TARGET_VERSION is missing $rel (or it is not a regular file)"
            return 1
        fi
    done
    # Optional files must still be regular files when present
    for rel in scripts/wifi-mode-check.sh scripts/gpio-button-monitor.sh \
        nginx/sites-available/lacylights-captive; do
        if { [ -e "$pkg/$rel" ] || [ -L "$pkg/$rel" ]; } && ! plain_file "$pkg" "$rel"; then
            error "$rel in the release is not a regular file"
            return 1
        fi
    done

    read -r version < "$pkg/VERSION" || true
    if [ "$version" != "${TARGET_VERSION#v}" ]; then
        error "VERSION in the release is '$version', expected '${TARGET_VERSION#v}'"
        return 1
    fi
    if ! grep -qxF "$SUPPORT_MARKER" "$pkg/scripts/run-update.sh"; then
        error "run-update.sh in the release lacks the line '$SUPPORT_MARKER'"
        return 1
    fi
    # Every script install_scripts may copy
    for rel in update-platform.sh update-repos.sh update-repos-wrapper.sh self-update.sh \
        run-update.sh wifi-mode-check.sh gpio-button-monitor.sh; do
        if [ -f "$pkg/scripts/$rel" ] && ! bash -n "$pkg/scripts/$rel"; then
            error "syntax error in scripts/$rel"
            return 1
        fi
    done
}

# new_temp <destination>: an empty temp file next to the destination, named in
# TEMP_FILE so that it can be removed if the update is interrupted.
new_temp() {
    TEMP_FILE=$(mktemp "$(dirname "$1")/.$(basename "$1").XXXXXX")
}

drop_temp() {
    [ -z "$TEMP_FILE" ] || rm -f "$TEMP_FILE"
    TEMP_FILE=""
}

# install_file <source> <destination> <mode> <owner>: write a temp file next to
# the destination, then rename it over the destination.
install_file() {
    new_temp "$2" || return 1
    if cp "$1" "$TEMP_FILE" && chmod "$3" "$TEMP_FILE" && chown "$4" "$TEMP_FILE" && mv -f "$TEMP_FILE" "$2"; then
        TEMP_FILE=""
        return 0
    fi
    drop_temp
    return 1
}

# restore_file <saved copy> <destination>: put a copy made with "cp -p" back,
# keeping its mode and owner, again by rename.
restore_file() {
    new_temp "$2" || return 1
    if cp -p "$1" "$TEMP_FILE" && mv -f "$TEMP_FILE" "$2"; then
        TEMP_FILE=""
        return 0
    fi
    drop_temp
    return 1
}

# Where each nginx site lives in a release
nginx_source() {
    case "$2" in
        lacylights) echo "$1/config/nginx/sites-available/lacylights" ;;
        *) echo "$1/nginx/sites-available/$2" ;;
    esac
}

# The output of nginx and systemctl is captured, so that a lost terminal or
# pipe cannot make them fail.
test_nginx() {
    local output
    output=$(nginx -t 2>&1) && return 0
    error "nginx -t failed: $output"
    return 1
}

reload_nginx() {
    local output
    systemctl is-active --quiet nginx || return 0
    output=$(systemctl reload nginx 2>&1) && return 0
    error "nginx reload failed: $output"
    return 1
}

# roll_back_site <site> <hash of the file that was being installed> <stamp>:
# put one site back, unless somebody has changed it since. Returns 1 when it
# needs restoring and cannot be.
roll_back_site() {
    local name="$1" installed="$2" dest="$NGINX_DIR/sites-available/$1" current
    local backup="$NGINX_DIR/$1.bak-$3"

    if [ -L "$dest" ]; then
        keep_edited_site "$name"
        return 0
    fi
    if [ -e "$dest" ]; then
        if [ -f "$backup" ] && cmp -s "$backup" "$dest"; then
            return 0
        fi
        if ! current=$(sha256_of "$dest"); then
            error "could not read the nginx site $name"
            return 1
        fi
        if [ "$current" != "$installed" ]; then
            keep_edited_site "$name"
            return 0
        fi
    fi
    if [ ! -f "$backup" ]; then
        error "the backup $backup is missing; see docs/TROUBLESHOOTING.md"
        return 1
    fi
    if ! restore_file "$backup" "$dest"; then
        error "could not restore $name; copy $backup back by hand"
        return 1
    fi
    say "restored the nginx site $name"
}

# A site changed by somebody else stays. The notice is written now, because
# the run may not get as far as write_notice.
keep_edited_site() {
    say "the nginx site $1 was changed since, keeping it"
    write_state "$NOTICE_FILE" "$EDITED_NOTICE" || error "could not write $NOTICE_FILE"
}

# roll_back_nginx: put back the sites named in the state file and load them.
# The state file is removed only once every site is settled, so a failure here
# is retried by the next run. Returns 1 when that did not happen.
roll_back_nginx() {
    local change entry failed=0
    local words=()

    change=$(cat "$STATE_FILE") || change=""
    if [[ ! "$change" =~ $STATE_PATTERN ]]; then
        error "$STATE_FILE is not valid; see docs/TROUBLESHOOTING.md"
        return 1
    fi
    read -r -a words <<< "$change"
    for entry in "${words[@]:1}"; do
        roll_back_site "${entry%%=*}" "${entry#*=}" "${words[0]}" || failed=1
    done
    [ "$failed" -eq 0 ] || return 1
    sync
    rm -f "$STATE_FILE" || return 1

    # "nginx -t" reads only the enabled sites: it does not check the captive
    # site unless that one is enabled.
    if test_nginx && reload_nginx; then
        say "the nginx config passes its test again"
    else
        error "nginx did not accept the config after the rollback; check: sudo nginx -t"
    fi
}

# on_signal <exit status>: undo an unfinished nginx change before leaving.
# Nothing here may stop the rollback, least of all a failed write.
on_signal() {
    set +e
    trap '' TERM INT HUP PIPE
    # After a hangup or a broken pipe nobody is reading. Write nowhere: a failed
    # write can leave text behind that ends up in a later $(...) (bash 3.2).
    case "$1" in
        129 | 141) exec >/dev/null 2>&1 ;;
    esac
    error "interrupted"
    drop_temp
    if [ -e "$STATE_FILE" ]; then
        roll_back_nginx
    fi
    exit "$1"
}

cleanup() {
    drop_temp
    [ -z "$WORK_DIR" ] || rm -rf "$WORK_DIR"
}

# update_nginx <pkgdir>: replace the installed site configs that still match a
# version LacyLights shipped. Sets NOTICE when a site is left as it is.
# Returns 1 only after a failed change, with the old files restored (or, if
# that failed too, with the state file kept for the next run).
update_nginx() {
    local pkg="$1" name source dest stamp change sum
    local pending=()

    if ! command -v nginx >/dev/null 2>&1; then
        NOTICE="nginx is not installed, so its config was not updated"
        return 0
    fi
    dest="$NGINX_DIR/sites-available/lacylights"
    if [ ! -f "$dest" ] && [ ! -L "$dest" ]; then
        NOTICE="nginx site file is missing, so the nginx config was not updated"
        return 0
    fi

    for name in "${NGINX_SITES[@]}"; do
        source=$(nginx_source "$pkg" "$name")
        dest="$NGINX_DIR/sites-available/$name"
        [ -f "$source" ] || continue
        # A link was put there by hand: replacing it would drop the link
        if [ -L "$dest" ]; then
            NOTICE="$EDITED_NOTICE"
            continue
        fi
        [ -f "$dest" ] || continue
        cmp -s "$source" "$dest" && continue
        if ! grep -qxF "$(sha256_of "$dest")  $name" "$pkg/config/nginx/shipped.sha256"; then
            NOTICE="$EDITED_NOTICE"
            continue
        fi
        pending+=("$name")
    done
    [ "${#pending[@]}" -gt 0 ] || return 0

    # This checks only the enabled sites: it does not cover the captive site
    # unless that one is enabled.
    if ! test_nginx; then
        NOTICE="nginx config test already fails, so nginx was left unchanged; see docs/TROUBLESHOOTING.md"
        return 0
    fi

    stamp=$(date +%Y%m%d_%H%M%S)
    for name in "${pending[@]}"; do
        if ! cp -p "$NGINX_DIR/sites-available/$name" "$NGINX_DIR/$name.bak-$stamp"; then
            error "could not back up the nginx site $name"
            return 1
        fi
    done

    # From here until the new config is tested, the state file says how to
    # undo the change. The backups must be on disk before it names them.
    sync
    change="$stamp"
    for name in "${pending[@]}"; do
        if ! sum=$(sha256_of "$(nginx_source "$pkg" "$name")"); then
            error "could not read the new nginx site $name"
            return 1
        fi
        change="$change $name=$sum"
    done
    if ! write_state "$STATE_FILE" "$change"; then
        error "could not record the nginx change"
        return 1
    fi
    sync

    for name in "${pending[@]}"; do
        say "updating the nginx site $name (backup: $NGINX_DIR/$name.bak-$stamp)"
        if ! install_file "$(nginx_source "$pkg" "$name")" "$NGINX_DIR/sites-available/$name" 0644 root:root; then
            error "could not install the nginx site $name"
            roll_back_nginx || true
            return 1
        fi
    done

    if ! test_nginx || ! reload_nginx; then
        error "nginx rejected the new config"
        roll_back_nginx || true
        return 1
    fi
    sync
    rm -f "$STATE_FILE"
}

# install_scripts <pkgdir>: install the scripts. When one fails, those already
# replaced are put back. A run that is cut off here can leave a mix of old and
# new scripts, which the next update replaces: the version is not recorded yet.
install_scripts() {
    local pkg="$1" name done_name previous="$WORK_DIR/previous"
    local names=("${CORE_SCRIPTS[@]}")
    local installed=() lost=()

    for name in "${OPTIONAL_SCRIPTS[@]}"; do
        if [ -f "$SCRIPTS_DIR/$name" ] && [ -f "$pkg/scripts/$name" ]; then
            names+=("$name")
        fi
    done
    names+=("$LAST_SCRIPT")

    mkdir -p "$previous" "$SCRIPTS_DIR" || return 1
    for name in "${names[@]}"; do
        if [ -f "$SCRIPTS_DIR/$name" ] && ! cp -p "$SCRIPTS_DIR/$name" "$previous/$name"; then
            error "could not save a copy of $name"
            return 1
        fi
    done

    for name in "${names[@]}"; do
        if ! install_file "$pkg/scripts/$name" "$SCRIPTS_DIR/$name" 0755 lacylights:lacylights; then
            # Nothing is written until the old scripts are back: with the reader
            # of the output gone, a message would end the run
            # ${a[@]+...}: bash 3.2 rejects an empty array under "set -u"
            for done_name in ${installed[@]+"${installed[@]}"}; do
                if [ -f "$previous/$done_name" ]; then
                    restore_file "$previous/$done_name" "$SCRIPTS_DIR/$done_name" ||
                        lost+=("$done_name")
                else
                    rm -f "$SCRIPTS_DIR/$done_name"
                fi
            done
            error "could not install $name, putting the previous scripts back"
            [ "${#lost[@]}" -eq 0 ] || error "could not restore ${lost[*]}"
            return 1
        fi
        installed+=("$name")
    done
}

# write_state <file> <text>: a small root-owned file the backend can read,
# written by rename.
write_state() {
    new_temp "$1" || return 1
    if echo "$2" > "$TEMP_FILE" && chmod 0644 "$TEMP_FILE" && chown root:root "$TEMP_FILE" &&
        mv -f "$TEMP_FILE" "$1"; then
        TEMP_FILE=""
        return 0
    fi
    drop_temp
    return 1
}

write_notice() {
    if [ -z "$NOTICE" ]; then
        rm -f "$NOTICE_FILE"
    else
        say "$NOTICE"
        write_state "$NOTICE_FILE" "$NOTICE"
    fi
}

# is_optional <installed path>: a file that not every Pi has
is_optional() {
    case " lacylights-captive ${OPTIONAL_SCRIPTS[*]} " in
        *" ${1##*/} "*) return 0 ;;
    esac
    return 1
}

# list_file <file in the checkout> <installed path>
list_file() {
    local sum
    if [ ! -f "$1" ]; then
        is_optional "$2" && return 0
        error "$1 is missing"
        return 1
    fi
    sum=$(sha256_of "$1") || return 1
    echo "$sum  $2"
}

# list_platform_files <checkout>: every file an update would install from it
list_platform_files() {
    local name
    for name in "${NGINX_SITES[@]}"; do
        list_file "$(nginx_source "$1" "$name")" "$NGINX_DIR/sites-available/$name" || return 1
    done
    for name in "${CORE_SCRIPTS[@]}" "${OPTIONAL_SCRIPTS[@]}" "$LAST_SCRIPT"; do
        list_file "$1/scripts/$name" "$SCRIPTS_DIR/$name" || return 1
    done
}

# record_version <version>: the list on stdin says what a checkout would
# install. The version is recorded only when the Pi holds all of it. Otherwise
# the record is removed, so that the next update installs everything.
record_version() {
    local sum path listed=0
    local differing=()

    if ! require_root; then
        error "record-version must run as root (use sudo)"
        return 1
    fi
    if [[ ! "$1" =~ $VERSION_PATTERN ]]; then
        error "invalid version: $1"
        return 1
    fi
    umask 022
    mkdir -p "$PLATFORM_DIR" || return 1
    take_lock || return 1

    while read -r sum path; do
        [ -n "$path" ] || continue
        listed=$((listed + 1))
        if [ ! -e "$path" ] && [ ! -L "$path" ] && is_optional "$path"; then
            continue
        fi
        if [ -f "$path" ] && [ "$(sha256_of "$path")" = "$sum" ]; then
            continue
        fi
        differing+=("$path")
    done

    if [ "$listed" -gt 0 ] && [ "${#differing[@]}" -eq 0 ]; then
        write_state "$VERSION_FILE" "v${1#v}" || return 1
        say "platform version v${1#v} recorded"
    else
        rm -f "$VERSION_FILE" || return 1
        say "WARNING: platform version not recorded. Different from this checkout:"
        say "  ${differing[*]:-(no file list)}"
        say "a platform update installs the rest"
    fi
}

main() {
    local requested="${1:-latest}"

    case "$requested" in
        list-files)
            list_platform_files "${2:-}"
            return
            ;;
        record-version)
            record_version "${2:-}"
            return
            ;;
    esac
    if ! require_root; then
        error "update-platform.sh must run as root (use sudo)"
        return 1
    fi
    if [ "$requested" != "latest" ] && [[ ! "$requested" =~ $VERSION_PATTERN ]]; then
        error "Invalid version format: $requested"
        return 1
    fi

    umask 022
    mkdir -p "$PLATFORM_DIR" || return 1
    take_lock || return 1

    trap cleanup EXIT
    trap 'on_signal 129' HUP
    trap 'on_signal 130' INT
    trap 'on_signal 141' PIPE
    trap 'on_signal 143' TERM
    WORK_DIR=$(mktemp -d "$TMP_BASE/lacylights-platform.XXXXXX") || return 1
    NOTICE=""
    RECOVERED=false

    # Before anything else, also before "already at": undo a change that an
    # earlier run could not finish
    if [ -e "$STATE_FILE" ] || [ -L "$STATE_FILE" ]; then
        say "an earlier nginx change did not finish, restoring the previous config"
        roll_back_nginx || return 1
        # What is installed may no longer match the recorded version
        RECOVERED=true
    fi

    resolve_version "$requested" || return 1
    # A notice means something was left undone, so the same version is applied
    # again: that installs what can be installed now, and clears the notice
    if [ "$RECOVERED" = false ] && [ ! -e "$NOTICE_FILE" ] &&
        [ "$(cat "$VERSION_FILE" 2>/dev/null)" = "$TARGET_VERSION" ]; then
        # Rewritten although it does not change: the backend takes a replaced
        # version file as the proof that this run succeeded
        write_state "$VERSION_FILE" "$TARGET_VERSION" || return 1
        say "already at $TARGET_VERSION"
        return 0
    fi

    fetch_package || return 1
    validate_package "$WORK_DIR/pkg" || return 1
    update_nginx "$WORK_DIR/pkg" || return 1
    install_scripts "$WORK_DIR/pkg" || return 1
    write_notice || return 1
    # Last: the version is recorded only when everything above worked and is
    # on disk
    sync
    write_state "$VERSION_FILE" "$TARGET_VERSION" || return 1
    say "updated to $TARGET_VERSION"
}

# Run main only when executed. "exit" is inside the block so that bash never
# reads this file again after main has replaced it.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
    exit $?
fi

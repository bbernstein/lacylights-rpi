#!/usr/bin/env bash
#
# Tests for scripts/update-platform.sh and for the platform parts of
# scripts/run-update.sh, scripts/update-repos.sh and setup/04.
#
# Every case builds its own fake Pi in a temp folder and runs a copy of the
# script whose LACYLIGHTS_ROOT, NGINX_DIR and TMP_BASE point into it. PATH
# holds only stubs (curl, nginx, systemctl, chown) and links to plain tools,
# so nothing on the machine running the test is touched, a real nginx is never
# seen, and jq is left out as on a Pi.
#
# Usage: tests/update-platform-test.sh

set -euo pipefail
unset CDPATH

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/update-platform.sh"
EDITED_NOTICE="nginx config was edited by hand and was not updated; see docs/TROUBLESHOOTING.md"
SCRIPTS_ALWAYS=(update-platform.sh update-repos.sh update-repos-wrapper.sh self-update.sh run-update.sh)

# The three groups of cases share only what comes before the first of them, so
# they run side by side, each in its own temp folder
case "${TEST_GROUP:-}" in
    "" | updater | interrupted | install) ;;
    *)
        echo "unknown TEST_GROUP '$TEST_GROUP' (use updater, interrupted or install)" >&2
        exit 1
        ;;
esac

if [ -z "${TEST_GROUP:-}" ]; then
    LOGS=$(mktemp -d)
    trap 'rm -rf "$LOGS"' EXIT
    groups=(updater interrupted install)
    pids=()
    for group in "${groups[@]}"; do
        TEST_GROUP="$group" "$BASH" "${BASH_SOURCE[0]}" > "$LOGS/$group" 2>&1 &
        pids+=("$!")
    done
    failed=()
    for index in "${!groups[@]}"; do
        wait "${pids[$index]}" || failed+=("${groups[$index]}")
        cat "$LOGS/${groups[$index]}"
    done
    if [ "${#failed[@]}" -gt 0 ]; then
        echo "platform update tests FAILED in group(s): ${failed[*]}" >&2
        exit 1
    fi
    echo "all platform update tests passed"
    exit 0
fi

FAILURES=0
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

pass() { echo "  ok   - $1"; }
fail() { echo "  FAIL - $1" >&2; FAILURES=$((FAILURES + 1)); }
assert_eq() {
    if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (expected '$1', got '$2')"; fi
}
assert_has() {
    case "$1" in
        *"$2"*) pass "$3" ;;
        *) fail "$3 (no '$2' in: $1)" ;;
    esac
}
assert_lacks() {
    case "$1" in
        *"$2"*) fail "$3 (found '$2' in: $1)" ;;
        *) pass "$3" ;;
    esac
}
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
inode_of() {
    local inode rest
    # shellcheck disable=SC2034
    read -r inode rest <<< "$(ls -i "$1")"
    echo "$inode"
}
content() { cat "$1" 2>/dev/null || echo "<missing>"; }
sha_of() {
    local out
    if command -v sha256sum >/dev/null 2>&1; then
        out=$(sha256sum "$1")
    else
        out=$(shasum -a 256 "$1")
    fi
    echo "${out%% *}"
}

# --- Tools and stubs ---

TOOLS="$WORK/tools"
BIN="$WORK/bin"
mkdir -p "$TOOLS" "$BIN"
for tool in awk basename cat chmod cmp cp cut date dirname env find grep gzip head id \
    ln ls mkdir mkfifo mktemp mv perl python3 rm sed sha256sum shasum sleep sort stat sync tail tar tee tr wc; do
    path=$(command -v "$tool" || true)
    [ -z "$path" ] || ln -s "$path" "$TOOLS/$tool"
done
# Run the scripts under the same bash as this test (3.2 on macOS /bin/bash).
ln -s "$BASH" "$TOOLS/bash"

cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_STATE/curl.args"
out="" url="" code=false
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        -w) code=true; shift ;;
        --proto|--connect-timeout|--max-time|--retry) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
echo "$url" >> "$STUB_STATE/curl.log"
file="$STUB_DIST/${url#https://dist.lacylights.com/releases/rpi/}"
# Other components: <dist>/<component>/<file>
case "$file" in */https://*) file="$STUB_DIST/${url#https://dist.lacylights.com/releases/}" ;; esac
if [ ! -f "$file" ]; then
    [ "$code" = false ] || printf '404'
    exit 22
fi
if [ -n "$out" ]; then cp "$file" "$out"; else cat "$file"; fi
[ "$code" = false ] || printf '200'
STUB
cat > "$BIN/nginx" <<'STUB'
#!/usr/bin/env bash
# "nginx -t" fails when a site holds the word BROKEN or the test says so.
echo "nginx $*" >> "$STUB_STATE/calls.log"
# While it checks, a test may signal the update or kill the reader of its output
if [ "$1" = "-t" ]; then
    phase=after
    ! grep -qx "old main site" "$STUB_NGINX_DIR/sites-available/lacylights" 2>/dev/null || phase=before
    if [ "$phase" = after ] && [ -f "$STUB_STATE/signal-on-test" ]; then
        signal=$(cat "$STUB_STATE/signal-on-test")
        rm "${STUB_STATE:?}/signal-on-test"
        kill -"$signal" "$(cat "$STUB_STATE/script-pid")"
    fi
    if [ -f "$STUB_STATE/kill-reader-$phase" ]; then
        rm "${STUB_STATE:?}/kill-reader-$phase"
        kill -9 "$(cat "$STUB_STATE/reader-pid")"
        sleep 0.3
    fi
fi
echo "nginx: checking the configuration" >&2 || exit 1
[ ! -e "$STUB_STATE/nginx-broken" ] || exit 1
! grep -q BROKEN "$STUB_NGINX_DIR"/sites-available/* 2>/dev/null
STUB
cat > "$BIN/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "systemctl $*" >> "$STUB_STATE/calls.log"
if [ "$*" = "start nginx" ] && [ -f "$STUB_STATE/record-appears" ]; then
    echo "v9.0.0" > "$(cat "$STUB_STATE/record-appears")"
fi
case "$1" in
    is-active) [ ! -e "$STUB_STATE/nginx-inactive" ] ;;
    reload)
        if [ -e "$STUB_STATE/reload-fails-once" ]; then
            rm "$STUB_STATE/reload-fails-once"
            exit 1
        fi
        ;;
esac
STUB
# SC2016: the single-quoted lines are the stub's own code.
# shellcheck disable=SC2016
{
    echo '#!/usr/bin/env bash'
    echo 'if [ -f "${STUB_STATE:-/nonexistent}/cp-fails" ]; then'
    echo '    case "$*" in *"$(cat "$STUB_STATE/cp-fails")"*) exit 1 ;; esac'
    echo 'fi'
    echo "exec \"$(command -v cp)\" \"\$@\""
} > "$BIN/cp"
cat > "$BIN/chown" <<'STUB'
#!/usr/bin/env bash
echo "chown $*" >> "$STUB_STATE/calls.log"
if [ -f "$STUB_STATE/signal-on-chown" ]; then
    case "$*" in
        *"$(cat "$STUB_STATE/signal-on-chown")"*) kill -TERM "$(cat "$STUB_STATE/script-pid")" ;;
    esac
fi
if [ -f "$STUB_STATE/chown-fails" ]; then
    case "$*" in *"$(cat "$STUB_STATE/chown-fails")"*)
        if [ -f "$STUB_STATE/kill-reader-on-failure" ]; then
            kill -9 "$(cat "$STUB_STATE/reader-pid")"
            sleep 0.3
        fi
        exit 1
        ;;
    esac
fi
STUB
# macOS has no flock(1). This stand-in takes a real flock(2) lock on the
# caller's file descriptor, so the lock behaves as on a Pi.
if command -v flock >/dev/null 2>&1; then
    ln -s "$(command -v flock)" "$TOOLS/flock"
else
    cat > "$BIN/flock" <<'STUB'
#!/usr/bin/env bash
exec python3 -c 'import fcntl, sys
fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' "$2" 2>/dev/null
STUB
fi
chmod +x "$BIN"/*

# --- Fake releases and fake Pi ---

# make_package <dir> <X.Y.Z>: a release tree whose files all say "new".
make_package() {
    local dir="$1" version="$2" name
    mkdir -p "$dir/scripts" "$dir/config/nginx/sites-available" "$dir/nginx/sites-available"
    echo "$version" > "$dir/VERSION"
    for name in "${SCRIPTS_ALWAYS[@]}" wifi-mode-check.sh gpio-button-monitor.sh; do
        printf '#!/bin/bash\n# new %s\n' "$name" > "$dir/scripts/$name"
    done
    echo "# supports: lacylights-rpi" >> "$dir/scripts/run-update.sh"
    echo "new main site" > "$dir/config/nginx/sites-available/lacylights"
    echo "new captive site" > "$dir/nginx/sites-available/lacylights-captive"
    echo "old main site" > "$WORK/old-main"
    echo "old captive site" > "$WORK/old-captive"
    {
        echo "$(sha_of "$WORK/old-main")  lacylights"
        echo "$(sha_of "$WORK/old-captive")  lacylights-captive"
    } > "$dir/config/nginx/shipped.sha256"
}

# publish <X.Y.Z>: put $PKG on the fake dist server as that release and as latest.
publish() {
    local version="$1" archive="lacylights-rpi-$1.tar.gz"
    tar -czf "$DIST/$archive" -C "$PKG" .
    printf '{"version": "%s", "url": "https://dist.lacylights.com/releases/rpi/%s", "sha256": "%s"}\n' \
        "$version" "$archive" "$(sha_of "$DIST/$archive")" > "$DIST/$version.json"
    cp "$DIST/$version.json" "$DIST/latest.json"
}

# new_case <name>: a Pi on platform v0.2.23 and a published release 0.2.24.
new_case() {
    CASE="$WORK/cases/$1"
    echo "# $1"
    PI="$CASE/opt/lacylights"
    SCRIPTS="$PI/scripts"
    PLATFORM="$PI/platform"
    NGINX="$CASE/etc/nginx"
    DIST="$CASE/dist"
    STATE="$CASE/state"
    PKG="$CASE/pkg"
    mkdir -p "$SCRIPTS" "$PLATFORM" "$NGINX/sites-available" "$DIST" "$STATE" "$CASE/tmp" "$CASE/runner"
    local name
    for name in "${SCRIPTS_ALWAYS[@]}"; do
        printf '#!/bin/bash\n# old %s\n' "$name" > "$SCRIPTS/$name"
    done
    echo "v0.2.23" > "$PLATFORM/.lacylights-version"
    echo "old main site" > "$NGINX/sites-available/lacylights"
    make_package "$PKG" 0.2.24
    publish 0.2.24
}

# reroot <copy>: update-platform.sh pointed at this case's fake Pi.
reroot() {
    sed -e "s|^LACYLIGHTS_ROOT=.*|LACYLIGHTS_ROOT=\"$PI\"|" \
        -e "s|^NGINX_DIR=.*|NGINX_DIR=\"$NGINX\"|" \
        -e "s|^TMP_BASE=.*|TMP_BASE=\"$CASE/tmp\"|" \
        -e "s|^require_root() .*|require_root() { true; }|" \
        "$SCRIPT" > "$1"
    chmod +x "$1"
}

in_pi() {
    STUB_STATE="$STATE" STUB_DIST="$DIST" STUB_NGINX_DIR="$NGINX" PATH="$BIN:$TOOLS" "$@"
}

# run_update [args]: sets RC and OUT.
run_update() {
    reroot "$CASE/runner/update-platform.sh"
    RC=0
    OUT=$(in_pi bash "$CASE/runner/update-platform.sh" "$@" 2>&1) || RC=$?
}

# Everything an update may change, as "mode hash path" lines.
snapshot() {
    local file
    find "$PI" "$NGINX" -type f ! -name '.lock' | sort | while IFS= read -r file; do
        echo "$(mode_of "$file") $(sha_of "$file") ${file#"$CASE"/}"
    done
}

assert_scripts_new() {
    local name bad=""
    for name in "${SCRIPTS_ALWAYS[@]}"; do
        case "$(content "$SCRIPTS/$name")" in
            *"# new $name"*) ;;
            *) bad="$bad $name" ;;
        esac
    done
    if [ -z "$bad" ]; then pass "all scripts are replaced"; else fail "all scripts are replaced (not:$bad)"; fi
}

assert_installed() {
    assert_eq 0 "$RC" "update succeeds ($OUT)"
    assert_eq "v0.2.24" "$(content "$PLATFORM/.lacylights-version")" "version file records v0.2.24"
    assert_scripts_new
}

# assert_refused <text>: the run failed with <text> and changed nothing.
assert_refused() {
    assert_eq 1 "$RC" "update is refused"
    assert_has "$OUT" "$1" "the reason is reported"
    assert_eq "$BEFORE" "$(snapshot)" "nothing installed is changed"
    assert_eq "" "$(ls -A "$CASE/tmp")" "temp folder is removed"
}

if [ "$TEST_GROUP" = updater ]; then
# --- update-platform.sh ---

new_case happy_path
run_update
assert_installed
assert_eq "new main site" "$(content "$NGINX/sites-available/lacylights")" "main site is replaced"
assert_eq 644 "$(mode_of "$NGINX/sites-available/lacylights")" "main site has mode 644"
assert_eq 755 "$(mode_of "$SCRIPTS/run-update.sh")" "scripts have mode 755"
assert_eq 644 "$(mode_of "$PLATFORM/.lacylights-version")" "version file is readable by the backend"
calls=$(content "$STATE/calls.log")
assert_has "$calls" "chown lacylights:lacylights $SCRIPTS/.run-update.sh." "scripts are owned by lacylights"
assert_has "$calls" "chown root:root $NGINX/sites-available/.lacylights." "site is owned by root"
assert_has "$calls" "systemctl reload nginx" "nginx is reloaded"
assert_eq "" "$(grep -v -- '--proto =https' "$STATE/curl.args" || true)" "every download is https only"
assert_eq "" "$(grep -v -- '--max-time 60 ' "$STATE/curl.args" || true)" "every download is limited to 60 seconds"
assert_eq "<missing>" "$(content "$PLATFORM/nginx-change")" "no unfinished nginx change is left"
assert_lacks "$calls" "restart" "nginx is never restarted"
assert_eq "old main site" "$(cat "$NGINX"/lacylights.bak-*)" "old site is backed up outside sites-available"
assert_eq "<missing>" "$(content "$PLATFORM/notice")" "no notice"
assert_eq "<missing>" "$(content "$NGINX/sites-available/lacylights-captive")" "absent captive site is not created"
assert_eq "<missing>" "$(content "$SCRIPTS/wifi-mode-check.sh")" "absent wifi script is not added"
assert_eq "<missing>" "$(content "$SCRIPTS/gpio-button-monitor.sh")" "absent gpio script is not added"
assert_eq "" "$(ls -A "$CASE/tmp")" "temp folder is removed"
assert_eq "" "$(find "$SCRIPTS" "$NGINX/sites-available" -name '.*' -type f)" "no temp files are left behind"
assert_has "$(grep "chown lacylights:lacylights $SCRIPTS/" "$STATE/calls.log" | tail -n 1)" \
    "/.run-update.sh." "run-update.sh is installed last"

new_case optional_scripts_and_captive
printf '#!/bin/bash\n# old\n' > "$SCRIPTS/wifi-mode-check.sh"
printf '#!/bin/bash\n# old\n' > "$SCRIPTS/gpio-button-monitor.sh"
echo "old captive site" > "$NGINX/sites-available/lacylights-captive"
run_update v0.2.24
assert_installed
assert_has "$(content "$SCRIPTS/wifi-mode-check.sh")" "# new wifi-mode-check.sh" "installed wifi script is updated"
assert_has "$(content "$SCRIPTS/gpio-button-monitor.sh")" "# new gpio-button-monitor.sh" "installed gpio script is updated"
assert_eq "new captive site" "$(content "$NGINX/sites-available/lacylights-captive")" "installed captive site is updated"

new_case already_current
echo "v0.2.24" > "$PLATFORM/.lacylights-version"
BEFORE=$(snapshot)
run_update 0.2.24
assert_eq 0 "$RC" "succeeds"
assert_has "$OUT" "already at v0.2.24" "says it is already installed"
assert_eq "$BEFORE" "$(snapshot)" "nothing is changed"
assert_lacks "$(content "$STATE/curl.log")" ".tar.gz" "the archive is not downloaded"

# The backend takes a replaced version file as the proof that this run
# succeeded: every successful run rewrites it, a failed run never touches it
identity_of() {
    python3 -c 'import os, sys
st = os.stat(sys.argv[1])
print(st.st_ino, st.st_mtime_ns)' "$1"
}
record_current() {
    echo "v0.2.24" > "$PLATFORM/.lacylights-version"
    touch -t 202001010000 "$PLATFORM/.lacylights-version"
    VERSION_BEFORE=$(identity_of "$PLATFORM/.lacylights-version")
}
assert_version_untouched() {
    assert_eq "$VERSION_BEFORE" "$(identity_of "$PLATFORM/.lacylights-version")" "the version file is not touched"
    assert_eq "v0.2.24" "$(content "$PLATFORM/.lacylights-version")" "and keeps its content"
}

new_case already_current_rewrites_the_version
record_current
run_update
assert_eq 0 "$RC" "succeeds ($OUT)"
assert_has "$OUT" "already at v0.2.24" "says it is already installed"
if [ "${VERSION_BEFORE%% *}" != "$(inode_of "$PLATFORM/.lacylights-version")" ]; then
    pass "the version file is replaced"
else
    fail "the version file is replaced"
fi
assert_eq "v0.2.24" "$(content "$PLATFORM/.lacylights-version")" "with the same version"
assert_eq 644 "$(mode_of "$PLATFORM/.lacylights-version")" "and mode 644"

new_case already_current_but_the_rewrite_fails
record_current
echo "/..lacylights-version." > "$STATE/chown-fails"
run_update
assert_eq 1 "$RC" "fails"
assert_version_untouched

# A notice makes the recorded version run again; here that run fails
new_case failed_rerun_nginx_rejects_the_site
record_current
echo "left over" > "$PLATFORM/notice"
echo "BROKEN" > "$PKG/config/nginx/sites-available/lacylights"
publish 0.2.24
run_update
assert_eq 1 "$RC" "fails"
assert_version_untouched

new_case failed_rerun_download_fails
record_current
echo "left over" > "$PLATFORM/notice"
rm "${DIST:?}"/*.tar.gz
run_update
assert_eq 1 "$RC" "fails"
assert_version_untouched

new_case bad_version_argument
BEFORE=$(snapshot)
run_update '1.2.3;id'
assert_refused "Invalid version"
assert_eq "<missing>" "$(content "$STATE/curl.log")" "nothing is requested"

new_case not_root
printf '#!/bin/sh\necho 1000\n' > "$CASE/runner/id"
chmod +x "$CASE/runner/id"
sed -e "s|^LACYLIGHTS_ROOT=.*|LACYLIGHTS_ROOT=\"$PI\"|" "$SCRIPT" > "$CASE/runner/plain.sh"
BEFORE=$(snapshot)
RC=0
OUT=$(STUB_STATE="$STATE" PATH="$CASE/runner:$BIN:$TOOLS" bash "$CASE/runner/plain.sh" 2>&1) || RC=$?
assert_eq 1 "$RC" "refused without root"
assert_has "$OUT" "must run as root" "says it needs root"
assert_eq "$BEFORE" "$(snapshot)" "nothing is changed"

new_case checksum_wrong
printf 'x' >> "$DIST/lacylights-rpi-0.2.24.tar.gz"
BEFORE=$(snapshot)
run_update
assert_refused "checksum mismatch"

new_case checksum_missing
sed -e 's/, "sha256": "[0-9a-f]*"//' "$DIST/latest.json" > "$DIST/latest.tmp"
mv "$DIST/latest.tmp" "$DIST/latest.json"
BEFORE=$(snapshot)
run_update
assert_refused "no SHA-256"

new_case metadata_is_for_another_version
cp "$DIST/0.2.24.json" "$DIST/0.2.25.json"
BEFORE=$(snapshot)
run_update 0.2.25
assert_refused "is for version '0.2.24'"

new_case package_without_update_platform
rm "$PKG/scripts/update-platform.sh"
publish 0.2.24
BEFORE=$(snapshot)
run_update
assert_refused "scripts/update-platform.sh"

new_case package_without_marker
printf '#!/bin/bash\n' > "$PKG/scripts/run-update.sh"
publish 0.2.24
BEFORE=$(snapshot)
run_update
assert_refused "supports: lacylights-rpi"

new_case version_mismatch_in_package
echo "0.2.22" > "$PKG/VERSION"
publish 0.2.24
BEFORE=$(snapshot)
run_update
assert_refused "VERSION"

new_case syntax_error
printf '#!/bin/bash\nif true; then\n' > "$PKG/scripts/self-update.sh"
publish 0.2.24
BEFORE=$(snapshot)
run_update
assert_refused "syntax error"

new_case symlinked_file
rm "$PKG/scripts/update-repos.sh"
ln -s self-update.sh "$PKG/scripts/update-repos.sh"
publish 0.2.24
BEFORE=$(snapshot)
run_update
assert_refused "scripts/update-repos.sh"

new_case symlinked_folder
mv "$PKG/config" "$PKG/real-config"
ln -s real-config "$PKG/config"
publish 0.2.24
BEFORE=$(snapshot)
run_update
assert_refused "config/nginx"

for rel in scripts/wifi-mode-check.sh nginx/sites-available/lacylights-captive; do
    new_case "symlinked_optional_${rel##*/}"
    rm "${PKG:?}/${rel:?}"
    ln -s /etc/hosts "$PKG/$rel"
    publish 0.2.24
    BEFORE=$(snapshot)
    run_update
    assert_refused "$rel in the release is not a regular file"
done

for name in lacylights lacylights-captive; do
    new_case "symlinked_site_$name"
    echo "old captive site" > "$NGINX/sites-available/lacylights-captive"
    # The content matches a shipped version: the link alone marks it as edited
    mv "$NGINX/sites-available/$name" "$CASE/own-$name"
    ln -s "$CASE/own-$name" "$NGINX/sites-available/$name"
    run_update
    assert_installed
    if [ -L "$NGINX/sites-available/$name" ]; then pass "the link is kept"; else fail "the link is kept"; fi
    assert_has "$(content "$CASE/own-$name")" "old " "its target is untouched"
    assert_eq "$EDITED_NOTICE" "$(content "$PLATFORM/notice")" "notice explains"
done

new_case edited_nginx_is_kept_then_notice_cleared
echo "hand edited" > "$NGINX/sites-available/lacylights"
echo "old captive site" > "$NGINX/sites-available/lacylights-captive"
run_update
assert_installed
assert_eq "hand edited" "$(content "$NGINX/sites-available/lacylights")" "edited site is kept"
assert_eq "new captive site" "$(content "$NGINX/sites-available/lacylights-captive")" "the unedited site is still updated"
assert_eq "$EDITED_NOTICE" "$(content "$PLATFORM/notice")" "notice explains"
echo "old main site" > "$NGINX/sites-available/lacylights"
make_package "$PKG" 0.2.25
publish 0.2.25
run_update
assert_eq 0 "$RC" "a later update succeeds ($OUT)"
assert_eq "new main site" "$(content "$NGINX/sites-available/lacylights")" "site is replaced"
assert_eq "<missing>" "$(content "$PLATFORM/notice")" "notice is removed on a clean run"

# A notice means something was left undone: the same version is applied again
new_case notice_cleared_by_updating_again_after_the_shipped_site
echo "hand edited" > "$NGINX/sites-available/lacylights"
run_update
assert_installed
run_update
assert_eq 0 "$RC" "a second update succeeds ($OUT)"
assert_eq "hand edited" "$(content "$NGINX/sites-available/lacylights")" "a still edited site is kept"
assert_eq "$EDITED_NOTICE" "$(content "$PLATFORM/notice")" "and keeps its notice"
echo "new main site" > "$NGINX/sites-available/lacylights"
run_update
assert_eq 0 "$RC" "succeeds after the shipped site is installed ($OUT)"
assert_eq "<missing>" "$(content "$PLATFORM/notice")" "the notice is cleared"
assert_eq "v0.2.24" "$(content "$PLATFORM/.lacylights-version")" "same version"
run_update
assert_has "$OUT" "already at v0.2.24" "without a notice there is nothing to do"

new_case shipped_hash_of_another_site_does_not_count
echo "old captive site" > "$NGINX/sites-available/lacylights"
run_update
assert_installed
assert_eq "old captive site" "$(content "$NGINX/sites-available/lacylights")" "site is kept"

new_case nginx_broken_beforehand
touch "$STATE/nginx-broken"
run_update
assert_installed
assert_eq "old main site" "$(content "$NGINX/sites-available/lacylights")" "nginx is left alone"
assert_has "$(content "$PLATFORM/notice")" "nginx config test already fails" "notice explains"
assert_lacks "$(content "$STATE/calls.log")" "reload" "no reload"
rm "${STATE:?}/nginx-broken"
run_update
assert_eq 0 "$RC" "updating again after nginx is repaired succeeds ($OUT)"
assert_eq "new main site" "$(content "$NGINX/sites-available/lacylights")" "installs the new site"
assert_eq "<missing>" "$(content "$PLATFORM/notice")" "and clears the notice"

new_case nginx_absent
mv "$BIN/nginx" "$WORK/nginx.stub"
run_update
mv "$WORK/nginx.stub" "$BIN/nginx"
assert_installed
assert_eq "old main site" "$(content "$NGINX/sites-available/lacylights")" "site is left alone"
assert_has "$(content "$PLATFORM/notice")" "nginx is not installed" "notice explains"
run_update
assert_eq 0 "$RC" "updating again with nginx installed succeeds ($OUT)"
assert_eq "new main site" "$(content "$NGINX/sites-available/lacylights")" "installs the new site"
assert_eq "<missing>" "$(content "$PLATFORM/notice")" "and clears the notice"

new_case site_file_absent
rm "$NGINX/sites-available/lacylights"
run_update
assert_installed
assert_eq "<missing>" "$(content "$NGINX/sites-available/lacylights")" "no site is created"
assert_has "$(content "$PLATFORM/notice")" "nginx site file is missing" "notice explains"

new_case nginx_inactive
touch "$STATE/nginx-inactive"
run_update
assert_installed
assert_eq "new main site" "$(content "$NGINX/sites-available/lacylights")" "site is replaced"
assert_lacks "$(content "$STATE/calls.log")" "reload" "a stopped nginx is not reloaded"

new_case nginx_inactive_rollback
touch "$STATE/nginx-inactive"
echo "BROKEN" > "$PKG/config/nginx/sites-available/lacylights"
publish 0.2.24
run_update
assert_eq 1 "$RC" "update fails"
assert_eq "old main site" "$(content "$NGINX/sites-available/lacylights")" "main site is restored"
assert_has "$OUT" "the nginx config passes its test again" "says only that the test passes"
assert_lacks "$OUT" "loaded" "does not claim a stopped nginx loaded it"
assert_lacks "$(content "$STATE/calls.log")" "reload" "a stopped nginx is not reloaded"

# Both sites are being replaced; a failure must put both back.
for failure in test_fails_after_change reload_fails second_site_install_fails; do
    new_case "$failure"
    echo "old captive site" > "$NGINX/sites-available/lacylights-captive"
    case "$failure" in
        test_fails_after_change)
            echo "BROKEN" > "$PKG/config/nginx/sites-available/lacylights"
            publish 0.2.24
            ;;
        reload_fails) touch "$STATE/reload-fails-once" ;;
        second_site_install_fails) echo "/.lacylights-captive." > "$STATE/chown-fails" ;;
    esac
    BEFORE=$(snapshot)
    run_update
    assert_eq 1 "$RC" "update fails"
    assert_eq "old main site" "$(content "$NGINX/sites-available/lacylights")" "main site is restored byte for byte"
    assert_eq "old captive site" "$(content "$NGINX/sites-available/lacylights-captive")" "captive site is restored"
    assert_eq "$BEFORE" "$(snapshot | grep -v '\.bak-')" "scripts and version file are untouched"
    last=$(grep -E '^(nginx -t|systemctl reload)' "$STATE/calls.log" | tail -n 2 | tr '\n' ' ')
    assert_eq "nginx -t systemctl reload nginx " "$last" "the restored config is tested and reloaded"
    assert_eq "<missing>" "$(content "$PLATFORM/nginx-change")" "no unfinished nginx change is left"
done

fi

if [ "$TEST_GROUP" = interrupted ]; then
# --- Interrupted and unfinished nginx changes ---

# signalled: update-platform.sh with its process ID known to the stubs, and
# with SIGINT and SIGPIPE at their defaults. A test run in the background (or
# by CI) may start with them ignored, and bash cannot trap an ignored signal.
signalled() {
    # shellcheck disable=SC2016
    in_pi perl -e '$SIG{INT} = $SIG{PIPE} = "DEFAULT"; exec @ARGV or die' \
        bash -c 'echo $$ > "$0"; exec bash "$1"' "$STATE/script-pid" "$CASE/runner/update-platform.sh"
}

# signal_case <name> [site]: a release with that nginx site (default: one that
# nginx rejects), ready to run.
signal_case() {
    new_case "$1"
    echo "${2:-BROKEN}" > "$PKG/config/nginx/sites-available/lacylights"
    publish 0.2.24
    reroot "$CASE/runner/update-platform.sh"
    BEFORE=$(snapshot)
    RC=0
}

# interrupted_case <name> <signal> [site]: the signal reaches the update while
# nginx is checking the new site.
interrupted_case() {
    signal_case "$1" "${3:-BROKEN}"
    echo "$2" > "$STATE/signal-on-test"
    OUT=$(signalled 2>&1) || RC=$?
    # The stub may outlive a killed update for a moment, holding its lock
    exec 8> "$PLATFORM/.lock"
    until in_pi flock -n 8; do sleep 0.1; done
    exec 8>&-
}

assert_old_site() {
    assert_eq "old main site" "$(content "$NGINX/sites-available/lacylights")" "$1"
}
assert_settled() {
    assert_eq "<missing>" "$(content "$PLATFORM/nginx-change")" "the change is settled"
}
assert_no_temp_files() {
    assert_eq "" "$(find "$SCRIPTS" "$PLATFORM" "$NGINX/sites-available" -name '.*' -type f ! -name '.lock' \
        ! -name '.lacylights-version')" "no temp files are left behind"
}
assert_reloaded_last() {
    assert_eq "nginx -t systemctl reload nginx " \
        "$(grep -E '^(nginx -t|systemctl reload)' "$STATE/calls.log" | tail -n 2 | tr '\n' ' ')" \
        "the restored config is tested and reloaded"
}

for signal in TERM:143 INT:130 HUP:129; do
    interrupted_case "interrupted_by_${signal%:*}" "${signal%:*}"
    assert_eq "${signal#*:}" "$RC" "exits with 128 plus the signal number"
    assert_old_site "the old site is put back at once"
    assert_eq "$BEFORE" "$(snapshot | grep -v '\.bak-')" "scripts and version are untouched"
    assert_eq "" "$(ls -A "$CASE/tmp")" "temp folder is removed"
done

# A dropped ssh session: HUP arrives and messages can no longer be written.
# "stderr": it is closed. "outputs": the reader of stdout and stderr is gone.
# (Closing stdout before the start is no test of that: bash 3.2 then has a
# read-only file in its place.)
for gone in stderr outputs; do
    signal_case "hangup_with_${gone}_gone"
    echo HUP > "$STATE/signal-on-test"
    if [ "$gone" = stderr ]; then
        signalled >/dev/null 2>&- || RC=$?
    else
        mkfifo "$CASE/out"
        cat "$CASE/out" >/dev/null &
        echo "$!" > "$STATE/reader-pid"
        # Or bash 3.2 reports the killed reader into the dead pipe and dies itself
        disown
        touch "$STATE/kill-reader-after"
        signalled >"$CASE/out" 2>&1 || RC=$?
    fi
    assert_eq 129 "$RC" "exits 129"
    assert_old_site "the old site is put back"
    assert_reloaded_last
    assert_settled
done

# The reader of the output exits during the change. "before": while nginx
# checks the old config, so the next message comes between the record of the
# change and its test. "after": while nginx checks the rejected site.
for phase in before after; do
    if [ "$phase" = before ]; then
        signal_case "reader_gone_$phase" "new main site"
    else
        signal_case "reader_gone_$phase"
    fi
    mkfifo "$CASE/out"
    cat "$CASE/out" >/dev/null &
    echo "$!" > "$STATE/reader-pid"
    # Or bash 3.2 reports the killed reader into the dead pipe and dies itself
    disown
    touch "$STATE/kill-reader-$phase"
    signalled >"$CASE/out" 2>&1 || RC=$?
    assert_eq 141 "$RC" "exits 141"
    assert_old_site "the old site is in place"
    assert_eq "$BEFORE" "$(snapshot | grep -v '\.bak-')" "scripts and version are untouched"
    assert_settled
done

for temp in .lacylights. .update-repos.sh.; do
    signal_case "signal_during_install_of${temp}file" "new main site"
    echo "/$temp" > "$STATE/signal-on-chown"
    OUT=$(signalled 2>&1) || RC=$?
    assert_eq 143 "$RC" "exits 143"
    assert_no_temp_files
    assert_eq "v0.2.23" "$(content "$PLATFORM/.lacylights-version")" "version is untouched"
done

interrupted_case killed_then_run_again KILL
assert_eq 137 "$RC" "the first run is killed"
assert_eq "BROKEN" "$(content "$NGINX/sites-available/lacylights")" "the unchecked site is left on disk"
assert_has "$(content "$PLATFORM/nginx-change")" " lacylights=$(sha_of "$PKG/config/nginx/sites-available/lacylights")" \
    "the unfinished change records what was being installed"
run_update
assert_eq 1 "$RC" "the second run fails on the rejected site"
assert_has "$OUT" "did not finish" "says an earlier change is being undone"
assert_has "${OUT#*did not finish}" "downloading" "restores before the normal flow"
assert_old_site "the old site is back"
assert_eq "$BEFORE" "$(snapshot | grep -v '\.bak-')" "nothing is recorded"

# deploy.sh or setup/06 installed the same site and recorded the version
interrupted_case killed_then_installed_another_way KILL "new main site"
echo "v0.2.24" > "$PLATFORM/.lacylights-version"
run_update
assert_eq 0 "$RC" "succeeds ($OUT)"
assert_lacks "$OUT" "already at" "a recovery is followed by the full update"
assert_eq "new main site" "$(content "$NGINX/sites-available/lacylights")" "it ends with the current site"
assert_eq "v0.2.24" "$(content "$PLATFORM/.lacylights-version")" "and the current version"
assert_scripts_new
assert_settled

interrupted_case hand_fix_after_a_cut_off_update KILL
echo "hand fix" > "$NGINX/sites-available/lacylights"
rm "${NGINX:?}"/lacylights.bak-*
run_update
assert_eq 0 "$RC" "succeeds without the backup, which is not needed ($OUT)"
assert_eq "hand fix" "$(content "$NGINX/sites-available/lacylights")" "the hand fix is kept"
assert_eq "$EDITED_NOTICE" "$(content "$PLATFORM/notice")" "notice explains"
assert_settled

interrupted_case hand_fix_then_no_network KILL
echo "hand fix" > "$NGINX/sites-available/lacylights"
rm "${DIST:?}/latest.json"
run_update
assert_eq 1 "$RC" "the update fails"
assert_eq "hand fix" "$(content "$NGINX/sites-available/lacylights")" "the hand fix is kept"
assert_eq "$EDITED_NOTICE" "$(content "$PLATFORM/notice")" "the notice is written all the same"
assert_settled

interrupted_case link_after_a_cut_off_update KILL
mv "$NGINX/sites-available/lacylights" "$CASE/own-site"
ln -s "$CASE/own-site" "$NGINX/sites-available/lacylights"
run_update
assert_eq 0 "$RC" "succeeds ($OUT)"
if [ -L "$NGINX/sites-available/lacylights" ]; then pass "the link is kept"; else fail "the link is kept"; fi
assert_eq "BROKEN" "$(content "$CASE/own-site")" "its target is untouched"
assert_eq "$EDITED_NOTICE" "$(content "$PLATFORM/notice")" "notice explains"
assert_settled

interrupted_case already_back_after_a_cut_off_update KILL
echo "old main site" > "$NGINX/sites-available/lacylights"
rm "${DIST:?}/latest.json"
old_inode=$(inode_of "$NGINX/sites-available/lacylights")
run_update
assert_eq "$old_inode" "$(inode_of "$NGINX/sites-available/lacylights")" "a site equal to the backup is not touched"
assert_eq "<missing>" "$(content "$PLATFORM/notice")" "no notice"
assert_settled

interrupted_case removed_after_a_cut_off_update KILL
rm "${NGINX:?}/sites-available/lacylights"
rm "${DIST:?}/latest.json"
run_update
assert_old_site "a missing site is restored"
assert_settled

new_case two_sites_in_different_states
echo "old captive site" > "$NGINX/sites-available/lacylights-captive"
reroot "$CASE/runner/update-platform.sh"
echo KILL > "$STATE/signal-on-test"
signalled >/dev/null 2>&1 || true
exec 8> "$PLATFORM/.lock"
until in_pi flock -n 8; do sleep 0.1; done
exec 8>&-
assert_has "$(content "$PLATFORM/nginx-change")" " lacylights-captive=" "both sites are recorded"
echo "hand captive" > "$NGINX/sites-available/lacylights-captive"
rm "${DIST:?}/latest.json"
run_update
assert_old_site "the half-installed site is restored"
assert_eq "hand captive" "$(content "$NGINX/sites-available/lacylights-captive")" "the edited site is kept"
assert_eq "$EDITED_NOTICE" "$(content "$PLATFORM/notice")" "notice explains"
assert_settled

new_case restore_fails_then_runs_again
echo "BROKEN" > "$PKG/config/nginx/sites-available/lacylights"
publish 0.2.24
echo "-p $NGINX/lacylights.bak-" > "$STATE/cp-fails"
run_update
assert_eq 1 "$RC" "update fails"
assert_eq "BROKEN" "$(content "$NGINX/sites-available/lacylights")" "the site could not be restored"
assert_has "$(content "$PLATFORM/nginx-change")" " lacylights=" "the change stays recorded"
rm "${STATE:?}/curl.log"
# Even with the target version recorded, an unfinished change comes first
echo "v0.2.24" > "$PLATFORM/.lacylights-version"
run_update
assert_eq 1 "$RC" "the next run fails while the restore fails"
assert_has "$OUT" "could not restore lacylights" "says why"
assert_has "$(content "$PLATFORM/nginx-change")" " lacylights=" "the change is still recorded"
assert_eq "<missing>" "$(content "$STATE/curl.log")" "nothing else is done"
mv "$NGINX"/lacylights.bak-* "$CASE/saved-backup"
rm "${STATE:?}/cp-fails"
run_update
assert_eq 1 "$RC" "fails when the backup is missing"
assert_has "$OUT" "is missing" "says why"
assert_has "$(content "$PLATFORM/nginx-change")" " lacylights=" "the change is still recorded"
change=$(content "$PLATFORM/nginx-change")
mv "$CASE/saved-backup" "$NGINX/lacylights.bak-${change%% *}"
echo "new main site" > "$PKG/config/nginx/sites-available/lacylights"
publish 0.2.24
run_update
assert_eq 0 "$RC" "succeeds once the backup can be restored ($OUT)"
assert_eq "new main site" "$(content "$NGINX/sites-available/lacylights")" "then installs the current site"
assert_settled

number=0
hash=$(printf '%064d' 0)
for bad in "" "garbage" "20261224_101010" "20261224_101010 lacylights" "20261224_101010 lacylights=abc" \
    "20261224_101010 ../x=$hash" "20261224_101010 default=$hash" "2026_1 lacylights=$hash" \
    $'20261224_101010 lacylights='"$hash"$'\nlacylights='"$hash"; do
    number=$((number + 1))
    new_case "invalid_state_file_$number"
    echo "$bad" > "$PLATFORM/nginx-change"
    BEFORE=$(snapshot)
    run_update
    assert_refused "is not valid"
    assert_eq "<missing>" "$(content "$STATE/curl.log")" "nothing is requested"
done

new_case script_install_fails_midway
printf '#!/bin/bash\n# old\n' > "$SCRIPTS/wifi-mode-check.sh"
chmod 700 "$SCRIPTS/update-repos.sh"
rm "$SCRIPTS/self-update.sh"
echo "/.wifi-mode-check.sh." > "$STATE/chown-fails"
BEFORE=$(snapshot | grep -v etc/nginx)
run_update
assert_eq 1 "$RC" "update fails"
assert_eq "$BEFORE" "$(snapshot | grep -v etc/nginx)" "old scripts are back, the new one is removed, version unchanged"

# The reader of the output is gone when a script fails to install: every old
# script must be back before anything is written. "restore": one of the
# restores fails too, which must not stop the others.
for failing in install restore; do
    new_case "script_install_fails_with_reader_gone_$failing"
    reroot "$CASE/runner/update-platform.sh"
    echo "/.self-update.sh." > "$STATE/chown-fails"
    touch "$STATE/kill-reader-on-failure"
    expected=$(snapshot | grep -v etc/nginx)
    if [ "$failing" = restore ]; then
        echo "previous/update-platform.sh $SCRIPTS" > "$STATE/cp-fails"
        expected=$(echo "$expected" | grep -v 'scripts/update-platform.sh')
    fi
    mkfifo "$CASE/out"
    cat "$CASE/out" >/dev/null &
    echo "$!" > "$STATE/reader-pid"
    # Or bash 3.2 reports the killed reader into the dead pipe and dies itself
    disown
    RC=0
    signalled >"$CASE/out" 2>&1 || RC=$?
    assert_eq 141 "$RC" "exits 141"
    actual=$(snapshot | grep -v etc/nginx)
    [ "$failing" = install ] || actual=$(echo "$actual" | grep -v 'scripts/update-platform.sh')
    assert_eq "$expected" "$actual" "the old scripts are all back"
done

new_case replaces_itself_while_running
reroot "$SCRIPTS/update-platform.sh"
for _ in 1 2 3 4 5 6 7 8 9; do
    for _ in 1 2 3 4 5 6 7 8 9; do echo 'exit 97'; done
done >> "$PKG/scripts/update-platform.sh"
publish 0.2.24
old_inode=$(inode_of "$SCRIPTS/update-platform.sh")
RC=0
OUT=$(in_pi "$SCRIPTS/update-platform.sh" 2>&1) || RC=$?
assert_eq 0 "$RC" "the running script finishes ($OUT)"
assert_eq "v0.2.24" "$(content "$PLATFORM/.lacylights-version")" "version file is written"
assert_has "$(content "$SCRIPTS/update-platform.sh")" "exit 97" "it was replaced"
if [ "$old_inode" != "$(inode_of "$SCRIPTS/update-platform.sh")" ]; then
    pass "replaced by rename, not written in place"
else
    fail "replaced by rename, not written in place"
fi

new_case second_run_while_locked
exec 8> "$PLATFORM/.lock"
in_pi flock -n 8
BEFORE=$(snapshot)
run_update
assert_eq 1 "$RC" "second run is refused"
assert_has "$OUT" "already running" "says why"
assert_eq "$BEFORE" "$(snapshot)" "nothing is changed"
exec 8>&-
run_update
assert_installed

new_case metadata_with_jq
if command -v jq >/dev/null 2>&1; then
    ln -s "$(command -v jq)" "$TOOLS/jq"
    run_update
    rm "$TOOLS/jq"
    assert_installed
else
    pass "skipped: no jq on this machine"
fi

# The tree is put together the way release.yml does it, from the real files.
new_case release_archive_is_valid
copy_line=$(grep -E '^ *cp -r .* release-temp/$' "$REPO_ROOT/.github/workflows/release.yml")
mkdir "$CASE/release-temp"
(cd "$REPO_ROOT" && eval "${copy_line%release-temp/}\"\$CASE/release-temp/\"")
cp "$REPO_ROOT/VERSION" "$CASE/release-temp/"
for rel in nginx/sites-available/lacylights-captive config/nginx/sites-available/lacylights; do
    if cmp -s "$REPO_ROOT/$rel" "$CASE/release-temp/$rel"; then
        pass "archive holds $rel"
    else
        fail "archive holds $rel"
    fi
done
RC=0
OUT=$(
    # shellcheck source-path=SCRIPTDIR source=../scripts/update-platform.sh
    source "$SCRIPT"
    TARGET_VERSION="v$(cat "$REPO_ROOT/VERSION")"
    validate_package "$CASE/release-temp" 2>&1
) || RC=$?
assert_eq 0 "$RC" "the real release tree passes validation ($OUT)"

fi

if [ "$TEST_GROUP" = install ]; then
# --- run-update.sh ---

new_case run_update_sh
sed -e "s|^LOG_FILE=.*|LOG_FILE=\"$PI/logs/update.log\"|" "$REPO_ROOT/scripts/run-update.sh" > "$SCRIPTS/run-update.sh"
for name in update-repos.sh update-platform.sh; do
    printf '#!/bin/sh\necho "%s $*"\n' "$name" > "$SCRIPTS/$name"
    chmod +x "$SCRIPTS/$name"
done
chmod +x "$SCRIPTS/run-update.sh"
for args in "lacylights-rpi" "lacylights-rpi v0.2.24" "lacylights-go v1.0.0"; do
    # shellcheck disable=SC2086
    in_pi "$SCRIPTS/run-update.sh" $args >/dev/null 2>&1 || fail "run-update.sh $args"
done
log=$(content "$PI/logs/update.log")
assert_has "$log" "update-platform.sh latest" "platform update without a version asks for latest"
assert_has "$log" "update-platform.sh v0.2.24" "platform update passes the version"
assert_has "$log" "update-repos.sh update lacylights-go v1.0.0" "go still goes to update-repos.sh"
assert_has "$log" "Repository: lacylights-rpi" "platform update is logged"
if grep -qx '# supports: lacylights-rpi' "$REPO_ROOT/scripts/run-update.sh"; then
    pass "run-update.sh carries the support marker"
else
    fail "run-update.sh carries the support marker"
fi

# --- update-repos.sh ---

# repos <command...>: run update-repos.sh functions re-rooted on this case,
# with the fe and go updates replaced by a record of the call.
# SC2034, SC2329: the sourced script reads LOG_FILE and calls the replacements.
# SC2030: PATH is meant to stay inside the subshell.
# shellcheck disable=SC2034,SC2329,SC2030
repos() {
    (
        # shellcheck source=/dev/null
        source "$SCRIPTS/update-repos.sh"
        LACYLIGHTS_ROOT="$PI"
        LOG_FILE="$STATE/update.log"
        export STUB_STATE="$STATE" STUB_DIST="$DIST"
        PATH="$BIN:$TOOLS"
        eval "$(declare -f update_repo | sed '1s/update_repo/real_update_repo/')"
        update_repo() {
            if [ "$1" = "lacylights-rpi" ]; then
                real_update_repo "$@"
            else
                echo "$1" >> "$STATE/order"
            fi
        }
        cleanup_deprecated_mcp() { :; }
        is_root() { [ ! -e "$STATE/not-root" ]; }
        "$@"
    )
}

stub_platform() {
    printf '#!/bin/sh\necho "lacylights-rpi $*" >> "%s/order"\nexit %s\n' "$STATE" "$1" > "$SCRIPTS/update-platform.sh"
    chmod +x "$SCRIPTS/update-platform.sh"
}

order() { tr '\n' ' ' < "$STATE/order"; }

new_case update_repos_versions
cp "$REPO_ROOT/scripts/update-repos.sh" "$SCRIPTS/update-repos.sh"
json=$(repos main versions json 2>/dev/null)
assert_eq "v0.2.23 v0.2.24" \
    "$(echo "$json" | python3 -c 'import json,sys; d=json.load(sys.stdin).get("lacylights-rpi", {}); print(d.get("installed"), d.get("latest"))')" \
    "versions json reports the platform"
assert_has "$(repos main versions 2>/dev/null)" "lacylights-rpi: v0.2.23 (latest: v0.2.24)" "versions text reports the platform"
printf '[{"version": "%s"},\n {"version": "0.2.23"},\n {"version": "0.2.22"},\n {"version": "0.1.99"}]\n' \
    "0.10.0" > "$DIST/versions.json"
assert_eq "v0.10.0 v0.2.23 " "$(repos main available lacylights-rpi 2>/dev/null | tr '\n' ' ')" \
    "available lists only releases that can update the platform"
echo '[{"version": "0.2.22"}]' > "$DIST/versions.json"
assert_eq "[]" "$(repos main available lacylights-rpi 2>/dev/null)" "available is empty when all are too old"

# versions.json as published: a list for go and fe-server, and an object made by
# release-index/generate.sh for rpi
new_case update_repos_available_formats
cp "$REPO_ROOT/scripts/update-repos.sh" "$SCRIPTS/update-repos.sh"
mkdir -p "$DIST/go" "$DIST/fe-server"
cat > "$DIST/go/versions.json" <<'JSON'
[
  {"version": "0.8.12", "url": "https://example.invalid/go-0.8.12", "isPrerelease": false},
  {"version": "0.8.11", "url": "https://example.invalid/go-0.8.11", "isPrerelease": false}
]
JSON
cp "$DIST/go/versions.json" "$DIST/fe-server/versions.json"
cat > "$DIST/versions.json" <<'JSON'
{
  "component": "rpi",
  "generated": "2026-12-24T00:00:00Z",
  "count": 3,
  "versions": [
    {"version": "0.2.24", "url": "https://example.invalid/rpi-0.2.24", "isPrerelease": false},
    {"version": "0.2.23", "url": "https://example.invalid/rpi-0.2.23", "isPrerelease": false},
    {"version": "0.2.22", "url": "https://example.invalid/rpi-0.2.22", "isPrerelease": false}
  ]
}
JSON
available() { repos main available "$1" 2>/dev/null | tr '\n' ' '; }
check_available() {
    assert_eq "v0.2.24 v0.2.23 " "$(available lacylights-rpi)" "rpi object, $1"
    assert_eq "v0.8.12 v0.8.11 " "$(available lacylights-go)" "go list, $1"
    assert_eq "v0.8.12 v0.8.11 " "$(available lacylights-fe)" "fe list, $1"
}
check_available "without jq"
if command -v jq >/dev/null 2>&1; then
    ln -s "$(command -v jq)" "$TOOLS/jq"
    check_available "with jq"
    printf '[{"version": "0.2.24"}]\n' > "$DIST/versions.json"
    assert_eq "v0.2.24 " "$(available lacylights-rpi)" "rpi list, with jq"
    echo '{"component": "rpi", "count": 0, "versions": []}' > "$DIST/versions.json"
    assert_eq "[] " "$(available lacylights-rpi)" "an empty rpi object, with jq"
    rm "$TOOLS/jq"
else
    echo "  SKIPPED: the jq cases, jq is not installed on this machine"
fi

new_case update_repos_update
cp "$REPO_ROOT/scripts/update-repos.sh" "$SCRIPTS/update-repos.sh"
stub_platform 0
: > "$STATE/order"
repos main update lacylights-rpi v0.2.24 >/dev/null 2>&1 || fail "update lacylights-rpi v0.2.24"
repos main update lacylights-rpi >/dev/null 2>&1 || fail "update lacylights-rpi"
assert_eq "lacylights-rpi v0.2.24 lacylights-rpi latest " "$(order)" "update runs update-platform.sh with the version"
: > "$STATE/order"
repos main update-all >/dev/null 2>&1 || fail "update-all"
assert_eq "lacylights-fe lacylights-rpi latest lacylights-go " "$(order)" "update-all runs fe, platform, go"
: > "$STATE/order"
stub_platform 1
RC=0
repos main update-all >/dev/null 2>&1 || RC=$?
assert_eq 1 "$RC" "update-all reports a platform failure"
assert_eq "lacylights-fe lacylights-rpi latest lacylights-go " "$(order)" "a platform failure does not stop the go update"
: > "$STATE/order"
stub_platform 1
touch "$STATE/not-root"
: > "$STATE/order"
RC=0
out=$(repos main update-all 2>&1) || RC=$?
assert_eq 0 "$RC" "update-all without root does not fail because of the platform"
assert_eq "lacylights-fe lacylights-go " "$(order)" "without root only fe and go are updated"
assert_has "$out" "skipping lacylights-rpi" "without root the platform skip is reported"
rm "${STATE:?}/not-root"
: > "$STATE/order"
rm "${SCRIPTS:?}/update-platform.sh"
RC=0
repos main update-all >/dev/null 2>&1 || RC=$?
assert_eq 0 "$RC" "update-all still succeeds without update-platform.sh"
assert_eq "lacylights-fe lacylights-go " "$(order)" "fe and go are updated"
RC=0
repos main update lacylights-rpi >/dev/null 2>&1 || RC=$?
assert_eq 1 "$RC" "updating the platform without update-platform.sh fails"

# --- Who records the version ---

# checkout: this repository as a checkout of the fake Pi's installer, with
# update-platform.sh pointed at that Pi
checkout() {
    mkdir -p "$CASE/repo/setup" "$CASE/stubs" "$NGINX/sites-enabled"
    cp -R "$REPO_ROOT/scripts" "$REPO_ROOT/config" "$REPO_ROOT/nginx" "$REPO_ROOT/VERSION" "$CASE/repo/"
    reroot "$CASE/repo/scripts/update-platform.sh"
    printf '#!/bin/sh\nexec "$@"\n' > "$CASE/stubs/sudo"
    chmod +x "$CASE/stubs/sudo"
}

# install_checkout: the Pi holds what every install has, as in the checkout
install_checkout() {
    local name
    for name in "${SCRIPTS_ALWAYS[@]}"; do
        cp "$CASE/repo/scripts/$name" "$SCRIPTS/$name"
        chmod 755 "$SCRIPTS/$name"
    done
    cp "$CASE/repo/config/nginx/sites-available/lacylights" "$NGINX/sites-available/lacylights"
}

assert_not_recorded() {
    assert_eq "<missing>" "$(content "$PLATFORM/.lacylights-version")" "$1"
}

# --- Fresh install: setup/04 ---

new_case setup_permissions
mkdir -p "$CASE/repo/setup" "$CASE/stubs" "$CASE/etc/sudoers.d"
cp -R "$REPO_ROOT/scripts" "$REPO_ROOT/config" "$REPO_ROOT/VERSION" "$CASE/repo/"
sed -e "s|/opt/lacylights|$PI|g" -e "s|/etc/sudoers.d|$CASE/etc/sudoers.d|g" \
    -e "s|/home/lacylights|$CASE/home|g" \
    "$REPO_ROOT/setup/04-permissions-setup.sh" > "$CASE/repo/setup/04.sh"
printf '#!/bin/sh\nexec "$@"\n' > "$CASE/stubs/sudo"
for name in useradd groupadd usermod getent id visudo; do
    printf '#!/bin/sh\nexit 0\n' > "$CASE/stubs/$name"
done
chmod +x "$CASE/stubs"/*
rm -r "$PI"
RC=0
OUT=$(STUB_STATE="$STATE" PATH="$CASE/stubs:$BIN:$TOOLS" bash "$CASE/repo/setup/04.sh" 2>&1) || RC=$?
assert_eq 0 "$RC" "setup/04 succeeds ($OUT)"
for name in "${SCRIPTS_ALWAYS[@]}"; do
    if [ -x "$SCRIPTS/$name" ]; then pass "installs $name"; else fail "installs $name"; fi
done
assert_eq "<missing>" "$(content "$PLATFORM/.lacylights-version")" \
    "setup/04 records no version: nginx is not installed yet"

# --- Fresh install: setup/06 ---

# run_setup06 <VERSION content>: sets RC and OUT. The record is removed first.
run_setup06() {
    echo "$1" > "$CASE/repo/VERSION"
    rm -f "${PLATFORM:?}/.lacylights-version"
    setup06
}
# setup06: run it on the checkout and the Pi as they are
setup06() {
    sed -e "s|/opt/lacylights|$PI|g" -e "s|/etc/nginx|$NGINX|g" \
        "$REPO_ROOT/setup/06-nginx-setup.sh" > "$CASE/repo/setup/06.sh"
    RC=0
    OUT=$(STUB_STATE="$STATE" STUB_NGINX_DIR="$NGINX" PATH="$CASE/stubs:$BIN:$TOOLS" \
        bash "$CASE/repo/setup/06.sh" 2>&1) || RC=$?
}

new_case setup_nginx
checkout
install_checkout
for written in 0.2.23 v0.2.23; do
    run_setup06 "$written"
    assert_eq 0 "$RC" "setup/06 succeeds ($OUT)"
    assert_eq "v0.2.23" "$(content "$PLATFORM/.lacylights-version")" "setup/06 records v0.2.23 for '$written'"
done
echo "20261224_101010 lacylights=$(printf '%064d' 0)" > "$PLATFORM/nginx-change"
run_setup06 0.2.23
assert_eq "<missing>" "$(content "$PLATFORM/nginx-change")" "setup/06 drops an unfinished change it has replaced"
echo "kept" > "$PLATFORM/nginx-change"
touch "$STATE/nginx-broken"
run_setup06 0.2.23
assert_eq "kept" "$(content "$PLATFORM/nginx-change")" "but not when its config is rejected"
assert_eq 1 "$RC" "setup/06 fails on a rejected config"
assert_eq "<missing>" "$(content "$PLATFORM/.lacylights-version")" "no version is recorded then"

new_case fresh_install_records_the_version
checkout
rm -r "$PI" "$NGINX/sites-available/lacylights"
for name in useradd groupadd usermod getent id visudo; do
    printf '#!/bin/sh\nexit 0\n' > "$CASE/stubs/$name"
done
chmod +x "$CASE/stubs"/*
mkdir -p "$CASE/etc/sudoers.d"
sed -e "s|/opt/lacylights|$PI|g" -e "s|/etc/sudoers.d|$CASE/etc/sudoers.d|g" \
    -e "s|/home/lacylights|$CASE/home|g" \
    "$REPO_ROOT/setup/04-permissions-setup.sh" > "$CASE/repo/setup/04.sh"
STUB_STATE="$STATE" PATH="$CASE/stubs:$BIN:$TOOLS" bash "$CASE/repo/setup/04.sh" >/dev/null 2>&1 ||
    fail "setup/04 runs"
mkdir -p "$PLATFORM"
run_setup06 0.2.23
assert_eq 0 "$RC" "setup/06 succeeds ($OUT)"
assert_eq "v0.2.23" "$(content "$PLATFORM/.lacylights-version")" \
    "a fresh install records the version, with no optional file present"

new_case setup06_alone_on_an_older_pi
checkout
setup06
assert_eq 0 "$RC" "setup/06 succeeds ($OUT)"
assert_not_recorded "the record is removed: the scripts are old"
assert_has "$OUT" "$SCRIPTS/update-repos.sh" "the files that differ are named"
assert_has "$OUT" "platform update installs the rest" "and what to do"

new_case setup06_from_an_older_checkout
checkout
install_checkout
echo "# newer" >> "$SCRIPTS/update-repos.sh"
echo "v0.2.30" > "$PLATFORM/.lacylights-version"
setup06
assert_not_recorded "a newer record does not survive an older checkout"

# Recording is best effort: setup/06 has stopped nginx by then and must start it
assert_setup06_finished() {
    assert_eq 0 "$RC" "setup/06 finishes ($OUT)"
    assert_has "$(content "$STATE/calls.log")" "systemctl start nginx" "nginx is started"
}

new_case setup06_while_an_update_holds_the_lock
checkout
install_checkout
exec 8> "$PLATFORM/.lock"
in_pi flock -n 8
setup06
exec 8>&-
assert_setup06_finished
assert_not_recorded "no record is left"
assert_has "$OUT" "Could not record the platform version" "and it says so"

new_case setup06_when_the_record_cannot_be_written
checkout
install_checkout
echo "v0.2.30" > "$PLATFORM/.lacylights-version"
echo "/..lacylights-version." > "$STATE/chown-fails"
setup06
assert_setup06_finished
assert_not_recorded "the old record is removed"

new_case setup06_when_nothing_can_be_removed
checkout
install_checkout
# "rm -f" fails on a folder
mkdir "$PLATFORM/nginx-change"
rm "$PLATFORM/.lacylights-version"
mkdir -p "$PLATFORM/.lacylights-version/x"
exec 8> "$PLATFORM/.lock"
in_pi flock -n 8
setup06
exec 8>&-
assert_setup06_finished
assert_has "$OUT" "Could not remove the record of an unfinished nginx change" "says so for the change"
assert_has "$OUT" "Could not remove the old platform version record" "and for the version"

new_case setup06_records_after_nginx_runs
checkout
install_checkout
setup06
assert_eq "systemctl version " \
    "$(grep -oE '^systemctl start nginx|^chown .*\.lacylights-version\.' "$STATE/calls.log" |
        sed -e 's/^systemctl.*/systemctl/' -e 's/^chown.*/version/' | tr '\n' ' ')" \
    "the version is written after nginx was started"

# --- deploy.sh, run as a whole ---

# deploy_setup: the checkout next to empty go and fe repositories, and stubs
# for everything deploy.sh runs. Over "ssh" only the platform record commands
# are carried out, on the fake Pi; everything is noted in deploy.log.
deploy_setup() {
    checkout
    cp -R "$REPO_ROOT/systemd" "$CASE/repo/"
    mkdir -p "$CASE/lacylights-go" "$CASE/lacylights-fe" "$CASE/deploy-bin"
    local name
    for name in ping rsync npm git sleep; do
        printf '#!/bin/sh\nexit 0\n' > "$CASE/deploy-bin/$name"
    done
    printf '#!/bin/sh\necho Query\n' > "$CASE/deploy-bin/curl"
    cat > "$CASE/deploy-bin/ssh" <<'STUB'
#!/usr/bin/env bash
while [ "$1" = "-o" ]; do shift 2; done
shift
command="$*"
echo "ssh $command" >> "$STUB_STATE/deploy.log"
if [ -f "$STUB_STATE/ssh-fails" ]; then
    case "$command" in *"$(cat "$STUB_STATE/ssh-fails")"*) exit 1 ;; esac
fi
case "$command" in
    *"rm -f /opt/lacylights/platform/"*)
        [ ! -e "$STUB_STATE/remove-fails" ] || exit 255
        ;;
    *"update-platform.sh record-version"*) ;;
    hostname)
        echo pi
        exit 0
        ;;
    *"nginx -t")
        [ ! -e "$STUB_STATE/nginx-broken" ]
        exit
        ;;
    *)
        cat >/dev/null
        exit 0
        ;;
esac
PATH="$FAKE_PI_PATH" exec /bin/sh -c "${command//\/opt\/lacylights/$FAKE_PI}"
STUB
    chmod +x "$CASE/deploy-bin"/*
}

# deploy [args]: run deploy.sh; sets RC and OUT.
# SC2031: PATH is only read here
# shellcheck disable=SC2031
deploy() {
    RC=0
    : > "$STATE/deploy.log"
    OUT=$(STUB_STATE="$STATE" FAKE_PI="$PI" FAKE_PI_PATH="$CASE/stubs:$BIN:$TOOLS" \
        PI_HOST=pi@pi.invalid PATH="$CASE/deploy-bin:$PATH" \
        "$BASH" "$CASE/repo/scripts/deploy.sh" --skip-local-build "$@" </dev/null 2>&1) || RC=$?
}

assert_deploy_finished() {
    assert_eq 0 "$RC" "deploy.sh finishes ($OUT)"
    assert_has "$OUT" "Services restarted successfully" "the services are restarted"
    assert_has "$OUT" "Deployment Complete" "and the later steps run"
}
records() { grep -c 'record-version' "$STATE/deploy.log" || true; }

new_case deploy_records_once
deploy_setup
install_checkout
for only in "" --backend-only --frontend-only; do
    rm -f "${PLATFORM:?}/.lacylights-version"
    # shellcheck disable=SC2086
    deploy $only
    assert_deploy_finished
    assert_eq 1 "$(records)" "records once (${only:-everything})"
    assert_eq "v$(content "$CASE/repo/VERSION")" "$(content "$PLATFORM/.lacylights-version")" \
        "the version is recorded"
done

new_case deploy_frontend_only_from_the_same_version
deploy_setup
install_checkout
version="v$(content "$CASE/repo/VERSION")"
echo "$version" > "$PLATFORM/.lacylights-version"
deploy --frontend-only
assert_deploy_finished
assert_eq "$version" "$(content "$PLATFORM/.lacylights-version")" "the record is kept"

new_case deploy_frontend_only_from_an_older_checkout
deploy_setup
install_checkout
echo "# newer" >> "$SCRIPTS/update-repos.sh"
echo "v9.0.0" > "$PLATFORM/.lacylights-version"
deploy --frontend-only
assert_deploy_finished
assert_not_recorded "the newer record is removed"

new_case deploy_to_a_pi_without_the_updater
deploy_setup
install_checkout
rm "${SCRIPTS:?}/update-platform.sh"
echo "v0.2.23" > "$PLATFORM/.lacylights-version"
deploy --frontend-only
assert_deploy_finished
assert_not_recorded "the record is removed"
assert_has "$OUT" "could not be recorded" "and it says so"

new_case deploy_while_an_update_holds_the_lock
deploy_setup
install_checkout
echo "v0.2.23" > "$PLATFORM/.lacylights-version"
exec 8> "$PLATFORM/.lock"
in_pi flock -n 8
deploy
exec 8>&-
assert_deploy_finished
assert_not_recorded "the record is removed"

new_case deploy_when_nothing_can_be_removed
deploy_setup
install_checkout
rm "${SCRIPTS:?}/update-platform.sh"
touch "$STATE/remove-fails"
deploy
assert_deploy_finished
assert_has "$OUT" "could not remove the record of an unfinished nginx change" "says so for the change"
assert_has "$OUT" "could not remove the recorded platform version" "and for the version"

new_case deploy_with_a_rejected_nginx_config
deploy_setup
install_checkout
echo "v0.2.23" > "$PLATFORM/.lacylights-version"
touch "$STATE/nginx-broken"
deploy --frontend-only
assert_deploy_finished
assert_not_recorded "the record is removed"
assert_eq 0 "$(records)" "and nothing is compared"

# --- The record is removed before anything it describes is changed ---

# recorded_pi <name>: a Pi that matches the checkout and has a newer record
recorded_pi() {
    new_case "$1"
    checkout
    install_checkout
    cp -R "$REPO_ROOT/systemd" "$REPO_ROOT/setup" "$CASE/repo/"
    echo "v9.0.0" > "$PLATFORM/.lacylights-version"
}
assert_record_kept() {
    assert_eq "v9.0.0" "$(content "$PLATFORM/.lacylights-version")" "$1"
}

# run_step <script in the fake checkout>: sets RC and OUT
run_step() {
    RC=0
    OUT=$(STUB_STATE="$STATE" STUB_NGINX_DIR="$NGINX" PATH="$CASE/stubs:$BIN:$TOOLS" \
        bash "$1" 2>&1) || RC=$?
}
reroot_setup() {
    sed -e "s|/opt/lacylights|$PI|g" -e "s|/etc/nginx|$NGINX|g" -e "s|/etc/sudoers.d|$CASE/etc/sudoers.d|g" \
        -e "s|/etc/systemd/system|$CASE/etc/systemd/system|g" -e "s|/home/lacylights|$CASE/home|g" \
        -e "s|/tmp/lacylights-setup|$CASE/tmp|g"
}
# setup/02 changes the whole network: only its captive portal step is run
setup02_captive() {
    # SC2016: the lines are the composed script's own code
    # shellcheck disable=SC2016
    {
        echo 'set -e'
        echo "SETUP_DIR=$CASE/repo"
        echo 'print_info() { echo "$1"; }; print_success() { echo "$1"; }; print_warning() { echo "$1"; }'
        sed -n '/^# Install captive portal nginx configuration/,/^# Create pre-configured AP/p' \
            "$REPO_ROOT/setup/02-network-setup.sh"
    } | reroot_setup > "$CASE/repo/setup/02.sh"
    run_step "$CASE/repo/setup/02.sh"
}
setup04() {
    local name
    for name in useradd groupadd usermod getent id visudo; do
        printf '#!/bin/sh\nexit 0\n' > "$CASE/stubs/$name"
    done
    chmod +x "$CASE/stubs"/*
    mkdir -p "$CASE/etc/sudoers.d"
    reroot_setup < "$REPO_ROOT/setup/04-permissions-setup.sh" > "$CASE/repo/setup/04.sh"
    run_step "$CASE/repo/setup/04.sh"
}
setup05() {
    mkdir -p "$PI/backend" "$CASE/etc/systemd/system"
    reroot_setup < "$REPO_ROOT/setup/05-service-install-go.sh" > "$CASE/repo/setup/05.sh"
    run_step "$CASE/repo/setup/05.sh"
}

recorded_pi setup02_removes_the_record_first
echo "lacylights-captive" > "$STATE/cp-fails"
setup02_captive
assert_eq 1 "$RC" "the captive site cannot be copied"
assert_not_recorded "the record was removed before"

recorded_pi setup04_from_an_older_checkout
echo "# older" >> "$CASE/repo/scripts/update-repos.sh"
setup04
assert_eq 0 "$RC" "setup/04 succeeds ($OUT)"
assert_not_recorded "a newer record does not survive"

recorded_pi setup04_removes_the_record_first
echo "update-repos.sh" > "$STATE/cp-fails"
setup04
assert_eq 1 "$RC" "a script cannot be copied"
assert_not_recorded "the record was removed before"

recorded_pi setup05_from_an_older_checkout
echo "# older" >> "$CASE/repo/scripts/wifi-mode-check.sh"
setup05
assert_eq 0 "$RC" "setup/05-go succeeds ($OUT)"
assert_not_recorded "a newer record does not survive"

for script in wifi-mode-check.sh gpio-button-monitor.sh; do
    # The case name must not hold the script name: the failing "cp" matches paths
    recorded_pi "setup05_removes_the_record_first_${script%%-*}"
    [ "$script" = wifi-mode-check.sh ] || rm "$CASE/repo/systemd/lacylights-wifi.service"
    echo "$script" > "$STATE/cp-fails"
    setup05
    assert_eq 1 "$RC" "the script cannot be copied"
    assert_not_recorded "the record was removed before"
done

recorded_pi setup05_that_changes_no_listed_file
rm "$CASE/repo/systemd/lacylights-wifi.service" "$CASE/repo/systemd/lacylights-gpio.service"
setup05
assert_eq 0 "$RC" "setup/05-go succeeds ($OUT)"
assert_record_kept "the record stays"

recorded_pi setup05_that_exits_early
rm "$CASE/repo/systemd/lacylights-go.service"
setup05
assert_eq 1 "$RC" "setup/05-go fails"
assert_record_kept "the record stays"

recorded_pi setup06_with_a_rejected_config
touch "$STATE/nginx-broken"
setup06
assert_eq 1 "$RC" "setup/06 fails"
assert_not_recorded "no record is left"

recorded_pi setup06_removes_the_record_first
echo "sites-available" > "$STATE/cp-fails"
setup06
assert_eq 1 "$RC" "the site cannot be copied"
assert_not_recorded "the record was removed before"

recorded_pi setup06_without_a_site_to_install
rm "$CASE/repo/config/nginx/sites-available/lacylights"
setup06
assert_eq 1 "$RC" "setup/06 fails"
assert_record_kept "nothing was changed, so the record stays"

# A platform update that held the lock can write its record while setup/06 runs
recorded_pi setup06_when_an_update_records_meanwhile
echo "$PLATFORM/.lacylights-version" > "$STATE/record-appears"
exec 8> "$PLATFORM/.lock"
in_pi flock -n 8
setup06
exec 8>&-
assert_eq 0 "$RC" "setup/06 succeeds ($OUT)"
assert_not_recorded "that record is removed too"

recorded_pi fresh_install_in_full
rm -r "$PI" "$NGINX/sites-available/lacylights"
setup02_captive
assert_eq 0 "$RC" "setup/02 captive step ($OUT)"
setup04
assert_eq 0 "$RC" "setup/04 ($OUT)"
setup05
assert_eq 0 "$RC" "setup/05-go ($OUT)"
setup06
assert_eq 0 "$RC" "setup/06 ($OUT)"
assert_eq "v$(content "$CASE/repo/VERSION")" "$(content "$PLATFORM/.lacylights-version")" \
    "02, 04, 05 and 06 end with a record"

# deploy_fails_at <name> <remote command that fails>
deploy_fails_at() {
    new_case "$1"
    deploy_setup
    install_checkout
    echo "v9.0.0" > "$PLATFORM/.lacylights-version"
    echo "$2" > "$STATE/ssh-fails"
    deploy
    assert_eq 1 "$RC" "deploy.sh fails"
}
deploy_fails_at deploy_whose_reload_fails "systemctl reload nginx"
assert_not_recorded "no record is left"
deploy_fails_at deploy_that_fails_writing_the_site "tee /etc/nginx/sites-available"
assert_not_recorded "the record was removed before"
deploy_fails_at deploy_that_fails_before_any_change "getent group"
assert_record_kept "the record stays"

new_case deploy_whose_script_copy_fails
deploy_setup
install_checkout
# No nginx file: the scripts are then the first listed files that change
rm "$CASE/repo/nginx/lacylights"
printf '#!/bin/sh\ncase "$*" in *update-platform.sh*) exit 1 ;; esac\n' > "$CASE/deploy-bin/rsync"
echo "v9.0.0" > "$PLATFORM/.lacylights-version"
deploy --backend-only
assert_eq 1 "$RC" "deploy.sh fails"
assert_not_recorded "the record was removed before"

# A new script that writes to a file a platform update installs must remove the
# record first, and needs a case above that shows it does so in time
writers=$(cd "$REPO_ROOT" && grep -lE '^[^#]*(/etc/nginx/sites-available/lacylights|/opt/lacylights/scripts/)' \
    setup/*.sh scripts/deploy*.sh scripts/setup-*.sh scripts/migrate-to-go.sh install.sh | tr '\n' ' ')
assert_eq "setup/02-network-setup.sh setup/04-permissions-setup.sh setup/05-service-install-go.sh\
 setup/06-nginx-setup.sh scripts/deploy.sh " "$writers" "these are the scripts that name installed files"
for script in $writers; do
    if grep -q 'rm -f /opt/lacylights/platform/.lacylights-version' "$REPO_ROOT/$script"; then
        pass "$script removes the record"
    else
        fail "$script removes the record"
    fi
done

# --- deploy.sh, single functions ---

# deploy_record <true|false> <VERSION content>: run deploy.sh's
# record_platform_version with ssh replaced by a local shell on the fake Pi.
# The record is removed first; deploy_check leaves it.
deploy_record() {
    echo "$2" > "$CASE/repo/VERSION"
    rm -f "${PLATFORM:?}/.lacylights-version"
    deploy_check "$1"
}
# SC2329, SC2031: the replacements are called by the function under test, and
# PATH is read, not lost.
# shellcheck disable=SC2329,SC2031
deploy_check() {
    OUT=$(
        eval "$(sed -n -e '/^forget_platform_version() {/,/^}/p' \
            -e '/^record_platform_version() {/,/^}/p' "$REPO_ROOT/scripts/deploy.sh")"
        print_info() { echo "$1"; }
        print_warning() { echo "WARNING $1"; }
        ssh() { STUB_STATE="$STATE" PATH="$CASE/stubs:$BIN:$TOOLS" /bin/sh -c "${2//\/opt\/lacylights/$PI}"; }
        # shellcheck disable=SC2034
        NGINX_DEPLOYED="$1" LOCAL_DIR="$CASE/repo" PI_HOST=pi.invalid
        record_platform_version 2>&1
    ) || fail "record_platform_version runs ($OUT)"
}

new_case deploy_version
checkout
install_checkout
for written in 0.2.23 v0.2.23; do
    deploy_record true "$written"
    assert_eq "v0.2.23" "$(content "$PLATFORM/.lacylights-version")" "deploy records v0.2.23 for '$written'"
done
deploy_record false 0.2.23
assert_eq "<missing>" "$(content "$PLATFORM/.lacylights-version")" "nothing is recorded when nginx failed"
assert_has "$OUT" "WARNING" "and it says so"
echo "kept" > "$PLATFORM/nginx-change"
# SC2329, SC2031: as for deploy_record above
# shellcheck disable=SC2329,SC2031
(
    eval "$(sed -n '/^settle_nginx_change() {/,/^}/p' "$REPO_ROOT/scripts/deploy.sh")"
    ssh() { PATH="$CASE/stubs:$PATH" sh -c "${2//\/opt\/lacylights/$PI}"; }
    # shellcheck disable=SC2034
    PI_HOST=pi.invalid
    settle_nginx_change
) || fail "settle_nginx_change runs"
assert_eq "<missing>" "$(content "$PLATFORM/nginx-change")" "deploy drops an unfinished change it has replaced"
assert_has "$(sed -n '/print_success "nginx reloaded"/,/else/p' "$REPO_ROOT/scripts/deploy.sh")" \
    "settle_nginx_change" "deploy.sh does so only after nginx passed and reloaded"
new_case deploy_with_old_optional_files
checkout
for optional in "$NGINX/sites-available/lacylights-captive" "$SCRIPTS/wifi-mode-check.sh" \
    "$SCRIPTS/gpio-button-monitor.sh"; do
    install_checkout
    rm -f "${NGINX:?}/sites-available/lacylights-captive" "${SCRIPTS:?}/wifi-mode-check.sh" \
        "${SCRIPTS:?}/gpio-button-monitor.sh"
    echo "old" > "$optional"
    echo "v0.2.23" > "$PLATFORM/.lacylights-version"
    deploy_check true
    assert_not_recorded "not recorded with an old ${optional##*/}"
    assert_has "$OUT" "$optional" "it is named"
done
cp "$CASE/repo/scripts/gpio-button-monitor.sh" "$SCRIPTS/gpio-button-monitor.sh"
deploy_check true
assert_eq "v$(content "$CASE/repo/VERSION")" "$(content "$PLATFORM/.lacylights-version")" \
    "recorded once the optional files that are there match"
deploy_check false
assert_not_recorded "a failed nginx step removes an earlier record"

new_case deploy_without_a_file_list
checkout
install_checkout
rm "$CASE/repo/scripts/self-update.sh"
echo "v0.2.23" > "$PLATFORM/.lacylights-version"
deploy_check true
assert_not_recorded "an incomplete checkout records nothing"
# The check on the Pi does not rely on the caller: no list, no record
for list in "" $'\n'; do
    echo "v0.2.23" > "$PLATFORM/.lacylights-version"
    in_pi bash "$CASE/repo/scripts/update-platform.sh" record-version v0.2.23 >/dev/null <<<"$list" ||
        fail "record-version runs"
    assert_not_recorded "an empty list records nothing"
done

# The list that setup/06 and deploy.sh compare is what an update installs
new_case file_list_matches_an_update
for name in wifi-mode-check.sh gpio-button-monitor.sh; do
    printf '#!/bin/bash\n# old\n' > "$SCRIPTS/$name"
done
echo "old captive site" > "$NGINX/sites-available/lacylights-captive"
BEFORE=$(snapshot)
run_update
assert_eq 0 "$RC" "the update succeeds ($OUT)"
# "diff" exits with 1 because there are differences
changed=$({ diff <(echo "$BEFORE") <(snapshot) || true; } | sed -n 's/^> [0-9]* [0-9a-f]* //p' |
    grep -vE '/platform/|\.bak-' | sed "s|^|$CASE/|" | sort)
listed=$(in_pi bash "$CASE/runner/update-platform.sh" list-files "$PKG" 2>&1)
assert_eq "$changed" "$(echo "$listed" | awk '{print $2}' | sort)" "it lists every file an update replaced"
wrong=$(echo "$listed" | while read -r sum path; do [ "$sum" = "$(sha_of "$path")" ] || echo "$path"; done)
assert_eq "" "$wrong" "with the content that was installed"
# deploy.sh installs nginx/lacylights, the updater the copy under config/
assert_eq "$(sha_of "$REPO_ROOT/config/nginx/sites-available/lacylights")" \
    "$(sha_of "$REPO_ROOT/nginx/lacylights")" "the two copies of the main site are the same"

# A file next to the caller must not be imported by the metadata parsing
new_case python_ignores_the_current_folder
mkdir "$CASE/cwd"
echo "raise SystemExit('planted module imported')" > "$CASE/cwd/json.py"
pushd "$CASE/cwd" >/dev/null
run_update
popd >/dev/null
assert_installed
assert_eq "" "$(cd "$REPO_ROOT/scripts" && grep -n 'python3 -c' update-platform.sh update-repos.sh \
    update-repos-wrapper.sh self-update.sh run-update.sh)" "every python3 call is isolated"

if grep -qx 'record_platform_version' "$REPO_ROOT/scripts/deploy.sh"; then
    pass "deploy.sh calls record_platform_version"
else
    fail "deploy.sh calls record_platform_version"
fi

fi

if [ "$FAILURES" -gt 0 ]; then
    echo "$FAILURES check(s) failed" >&2
    exit 1
fi

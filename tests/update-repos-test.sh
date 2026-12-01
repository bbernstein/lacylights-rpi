#!/usr/bin/env bash
#
# Tests for the lacylights-go DB preservation helpers in scripts/update-repos.sh
# (preserve_backend_db_state / restore_backend_db_state) and for its
# "run main only when executed" source guard.
#
# The helpers keep lacylights.db, -shm, -wal, -journal and lacylights-go's own
# SQLite backup directory (<dbdir>/backups, go#138) across a backend replace.
# That directory is NOT the update script's tarball dir ($LACYLIGHTS_ROOT/backups).
#
# Usage: tests/update-repos-test.sh

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/update-repos.sh"

FAILURES=0
TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

# shellcheck source-path=SCRIPTDIR source=../scripts/update-repos.sh
source "$SCRIPT"

# The sourced script points LOG_FILE at /opt/lacylights/logs/update.log; keep
# print_error -> log away from any real log file.
LOG_FILE="$TMP_ROOT/update.log"

pass() { echo "  ok   - $1"; }
fail() { echo "  FAIL - $1" >&2; FAILURES=$((FAILURES + 1)); }

assert_eq() {
    local expected="$1" actual="$2" message="$3"
    if [ "$expected" = "$actual" ]; then
        pass "$message"
    else
        fail "$message (expected '$expected', got '$actual')"
    fi
}

assert_ne() {
    local unexpected="$1" actual="$2" message="$3"
    if [ "$unexpected" != "$actual" ]; then
        pass "$message"
    else
        fail "$message (got '$actual')"
    fi
}

assert_file_content() {
    local path="$1" expected="$2" message="$3"
    if [ -f "$path" ] && [ "$(cat "$path")" = "$expected" ]; then
        pass "$message"
    elif [ -f "$path" ]; then
        fail "$message (content '$(cat "$path")', expected '$expected')"
    else
        fail "$message (missing $path)"
    fi
}

assert_file() {
    local path="$1" message="$2"
    if [ -f "$path" ]; then
        pass "$message"
    else
        fail "$message (missing $path)"
    fi
}

assert_absent() {
    local path="$1" message="$2"
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        pass "$message"
    else
        fail "$message ($path exists)"
    fi
}

assert_empty_dir() {
    local path="$1" message="$2"
    if [ -d "$path" ] && [ -z "$(ls -A "$path")" ]; then
        pass "$message"
    else
        fail "$message ($path is not an empty directory)"
    fi
}

# Portable octal permission bits: GNU stat, then BSD stat.
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

new_case() {
    CASE_DIR="$TMP_ROOT/$1"
    mkdir -p "$CASE_DIR"
    echo "# $1"
}

BAK1="lacylights.db.pre-fk-20261201T000000Z.bak"
BAK2="lacylights.db.pre-fk-20261202T000000Z.bak"

# make_src <dir> [all|dbonly|none]
#   all:    the 4 DB files plus backups/ (0700) with two .bak (0600) and nested/keep.txt
#   dbonly: lacylights.db only
#   none:   empty directory
# Timestamps are set LAST: any write after the touch would reset an mtime and
# let a timestamp-dropping copy pass vacuously.
make_src() {
    local dir="$1" kind="${2:-all}"
    mkdir -p "$dir"
    case "$kind" in
        all)
            echo "db-main" > "$dir/lacylights.db"
            echo "db-shm" > "$dir/lacylights.db-shm"
            echo "db-wal" > "$dir/lacylights.db-wal"
            echo "db-journal" > "$dir/lacylights.db-journal"
            mkdir -p "$dir/backups/nested"
            echo "bak-one" > "$dir/backups/$BAK1"
            echo "bak-two" > "$dir/backups/$BAK2"
            echo "nested-keep" > "$dir/backups/nested/keep.txt"
            chmod 600 "$dir/backups/$BAK1" "$dir/backups/$BAK2"
            chmod 700 "$dir/backups"
            touch -t 202001010000 "$dir/backups/$BAK1" "$dir/backups/$BAK2" \
                "$dir/backups/nested/keep.txt" "$TMP_ROOT/ref"
            ;;
        dbonly)
            echo "db-main" > "$dir/lacylights.db"
            ;;
        none)
            ;;
    esac
}

# Runs preserve then restore around a full delete of the source, like update_repo.
# Sets PRESERVE_RC and RESTORE_RC.
roundtrip() {
    local src="$1" stash="$2" target="$3"
    mkdir -p "$stash"
    if preserve_backend_db_state "$src" "$stash"; then PRESERVE_RC=0; else PRESERVE_RC=$?; fi
    rm -rf "$src"
    mkdir -p "$target"
    if restore_backend_db_state "$stash" "$target"; then RESTORE_RC=0; else RESTORE_RC=$?; fi
}

# --- All DB files and backups/ survive a replace ---
test_roundtrip_preserves_all_db_files_and_backups() {
    new_case "test_roundtrip_preserves_all_db_files_and_backups"
    make_src "$CASE_DIR/src" all
    roundtrip "$CASE_DIR/src" "$CASE_DIR/stash" "$CASE_DIR/new"
    assert_eq 0 "$PRESERVE_RC" "preserve returns 0"
    assert_eq 0 "$RESTORE_RC" "restore returns 0"
    assert_file_content "$CASE_DIR/new/lacylights.db" "db-main" "lacylights.db restored"
    assert_file_content "$CASE_DIR/new/lacylights.db-shm" "db-shm" "lacylights.db-shm restored"
    assert_file_content "$CASE_DIR/new/lacylights.db-wal" "db-wal" "lacylights.db-wal restored"
    assert_file_content "$CASE_DIR/new/lacylights.db-journal" "db-journal" "lacylights.db-journal restored"
    assert_file_content "$CASE_DIR/new/backups/$BAK1" "bak-one" "first backup restored"
    assert_file_content "$CASE_DIR/new/backups/$BAK2" "bak-two" "second backup restored"
    assert_file_content "$CASE_DIR/new/backups/nested/keep.txt" "nested-keep" "nested backup content restored"
}

# --- Modes and mtimes of backups/ are kept (go prunes by "newest 3") ---
test_roundtrip_keeps_modes_and_mtimes() {
    new_case "test_roundtrip_keeps_modes_and_mtimes"
    make_src "$CASE_DIR/src" all
    roundtrip "$CASE_DIR/src" "$CASE_DIR/stash" "$CASE_DIR/new"
    assert_eq 0 "$PRESERVE_RC" "preserve returns 0"
    assert_eq 0 "$RESTORE_RC" "restore returns 0"
    assert_eq 700 "$(mode_of "$CASE_DIR/new/backups")" "backups/ keeps mode 700"
    assert_eq 600 "$(mode_of "$CASE_DIR/new/backups/$BAK1")" "first backup keeps mode 600"
    assert_eq 600 "$(mode_of "$CASE_DIR/new/backups/$BAK2")" "second backup keeps mode 600"
    local f
    for f in "$CASE_DIR/new/backups/$BAK1" "$CASE_DIR/new/backups/$BAK2" \
        "$CASE_DIR/new/backups/nested/keep.txt"; do
        if [ -e "$f" ] && [ ! "$f" -nt "$TMP_ROOT/ref" ] && [ ! "$TMP_ROOT/ref" -nt "$f" ]; then
            pass "mtime kept for ${f#"$CASE_DIR"/}"
        else
            fail "mtime kept for ${f#"$CASE_DIR"/}"
        fi
    done
}

# --- Missing items are skipped, and nothing is created for them ---
test_absent_items_are_skipped_and_not_created() {
    new_case "test_absent_items_are_skipped_and_not_created"
    make_src "$CASE_DIR/src" dbonly
    roundtrip "$CASE_DIR/src" "$CASE_DIR/stash" "$CASE_DIR/new"
    assert_eq 0 "$PRESERVE_RC" "preserve returns 0"
    assert_eq 0 "$RESTORE_RC" "restore returns 0"
    assert_file_content "$CASE_DIR/new/lacylights.db" "db-main" "lacylights.db restored"
    local name
    for name in lacylights.db-shm lacylights.db-wal lacylights.db-journal backups; do
        assert_absent "$CASE_DIR/stash/$name" "stash has no $name"
        assert_absent "$CASE_DIR/new/$name" "target has no $name"
    done
}

# --- Nothing present: both helpers are no-ops ---
test_nothing_present_is_a_noop() {
    new_case "test_nothing_present_is_a_noop"
    make_src "$CASE_DIR/src" none
    roundtrip "$CASE_DIR/src" "$CASE_DIR/stash" "$CASE_DIR/new"
    assert_eq 0 "$PRESERVE_RC" "preserve returns 0"
    assert_eq 0 "$RESTORE_RC" "restore returns 0"
    assert_empty_dir "$CASE_DIR/stash" "stash stays empty"
    assert_empty_dir "$CASE_DIR/new" "target stays empty"
}

# --- A backups/ shipped in the new tree is replaced, never nested ---
test_restore_replaces_existing_backups_without_nesting() {
    new_case "test_restore_replaces_existing_backups_without_nesting"
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash"
    if preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "preserve returns 0"
    mkdir -p "$CASE_DIR/new/backups"
    echo "stale" > "$CASE_DIR/new/backups/stale.bak"
    if restore_backend_db_state "$CASE_DIR/stash" "$CASE_DIR/new"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "restore returns 0"
    assert_absent "$CASE_DIR/new/backups/backups" "no nested backups/backups"
    assert_absent "$CASE_DIR/new/backups/stale.bak" "stale backup replaced"
    assert_file "$CASE_DIR/new/backups/$BAK1" "first stashed backup present"
    assert_file "$CASE_DIR/new/backups/$BAK2" "second stashed backup present"
}

# --- Preserve fails (non-zero) when the stash cannot be written ---
test_preserve_fails_when_stash_unusable() {
    new_case "test_preserve_fails_when_stash_unusable"
    make_src "$CASE_DIR/src" all
    : > "$CASE_DIR/notadir"
    if preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/notadir" 2>/dev/null; then rc=0; else rc=$?; fi
    assert_ne 0 "$rc" "preserve returns non-zero when the stash is a regular file"
}

# --- Restore fails (non-zero) when the target cannot be written ---
test_restore_fails_when_target_unusable() {
    new_case "test_restore_fails_when_target_unusable"
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash"
    if preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "preserve returns 0"
    : > "$CASE_DIR/notadir"
    if restore_backend_db_state "$CASE_DIR/stash" "$CASE_DIR/notadir" 2>/dev/null; then rc=0; else rc=$?; fi
    assert_ne 0 "$rc" "restore returns non-zero when the target is a regular file"
}

# --- setup-local-pi.sh layout: repos/lacylights-go is a symlink to backend/ ---
test_symlinked_repo_dir_is_followed() {
    new_case "test_symlinked_repo_dir_is_followed"
    make_src "$CASE_DIR/backend" all
    ln -s "$CASE_DIR/backend" "$CASE_DIR/repo"
    mkdir -p "$CASE_DIR/stash"
    if preserve_backend_db_state "$CASE_DIR/repo" "$CASE_DIR/stash"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "preserve returns 0 through a symlinked repo dir"
    if [ -d "$CASE_DIR/stash/backups" ] && [ ! -L "$CASE_DIR/stash/backups" ]; then
        pass "stash/backups is a real directory"
    else
        fail "stash/backups is a real directory"
    fi
    assert_file "$CASE_DIR/stash/backups/$BAK1" "stash holds first backup"
    assert_file "$CASE_DIR/stash/backups/$BAK2" "stash holds second backup"
    assert_file "$CASE_DIR/backend/backups/$BAK1" "source first backup left in place"
    assert_file "$CASE_DIR/backend/backups/$BAK2" "source second backup left in place"
}

# --- Source guard: sourcing defines functions only; executing runs main ---
test_sourcing_skips_main_and_executing_runs_it() {
    new_case "test_sourcing_skips_main_and_executing_runs_it"
    local out
    # shellcheck disable=SC2016 # $1 is expanded by the inner bash
    if out=$(bash -c 'source "$1"; echo sourced-ok' _ "$SCRIPT" 2>&1); then rc=0; else rc=$?; fi
    assert_eq "sourced-ok" "$out" "sourcing does not run main"
    if out=$(bash "$SCRIPT" __no_such_command__ 2>&1); then rc=0; else rc=$?; fi
    assert_ne 0 "$rc" "executing with an unknown command exits non-zero"
    case "$out" in
        *"Unknown command"*|*"/opt/lacylights"*) pass "executing runs main" ;;
        *) fail "executing runs main (output: $out)" ;;
    esac
}

rc=0
test_roundtrip_preserves_all_db_files_and_backups
test_roundtrip_keeps_modes_and_mtimes
test_absent_items_are_skipped_and_not_created
test_nothing_present_is_a_noop
test_restore_replaces_existing_backups_without_nesting
test_preserve_fails_when_stash_unusable
test_restore_fails_when_target_unusable
test_symlinked_repo_dir_is_followed
test_sourcing_skips_main_and_executing_runs_it

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)" >&2; exit 1; }
echo "all tests passed"

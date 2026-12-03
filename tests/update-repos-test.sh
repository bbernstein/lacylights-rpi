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
# Also runs update_repo and restore_from_backup end to end on a re-rooted copy with
# stubbed systemd, sudo and network: the go rollback must put the old backend
# binary back.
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

# --- DB files keep mode and mtime (cp -p; as root it also keeps the owner) ---
test_roundtrip_keeps_db_file_modes_and_mtimes() {
    new_case "test_roundtrip_keeps_db_file_modes_and_mtimes"
    make_src "$CASE_DIR/src" all
    local old_umask name f
    old_umask=$(umask)
    # 0664 under umask 022: a plain cp would create the copy as 0644
    umask 022
    chmod 664 "$CASE_DIR/src/lacylights.db" "$CASE_DIR/src/lacylights.db-journal"
    chmod 660 "$CASE_DIR/src/lacylights.db-wal" "$CASE_DIR/src/lacylights.db-shm"
    for name in "${BACKEND_DB_FILES[@]}"; do
        touch -t 202001010000 "$CASE_DIR/src/$name"
    done
    roundtrip "$CASE_DIR/src" "$CASE_DIR/stash" "$CASE_DIR/new"
    umask "$old_umask"
    assert_eq 0 "$PRESERVE_RC" "preserve returns 0"
    assert_eq 0 "$RESTORE_RC" "restore returns 0"
    assert_eq 664 "$(mode_of "$CASE_DIR/new/lacylights.db")" "lacylights.db keeps mode 664"
    assert_eq 664 "$(mode_of "$CASE_DIR/new/lacylights.db-journal")" "lacylights.db-journal keeps mode 664"
    assert_eq 660 "$(mode_of "$CASE_DIR/new/lacylights.db-wal")" "lacylights.db-wal keeps mode 660"
    assert_eq 660 "$(mode_of "$CASE_DIR/new/lacylights.db-shm")" "lacylights.db-shm keeps mode 660"
    for name in "${BACKEND_DB_FILES[@]}"; do
        f="$CASE_DIR/new/$name"
        if [ -e "$f" ] && [ ! "$f" -nt "$TMP_ROOT/ref" ] && [ ! "$TMP_ROOT/ref" -nt "$f" ]; then
            pass "mtime kept for $name"
        else
            fail "mtime kept for $name"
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

# --- A failed DB-file copy alone aborts preserve (no backups/ to fail too) ---
test_preserve_fails_when_db_file_copy_fails() {
    new_case "test_preserve_fails_when_db_file_copy_fails"
    make_src "$CASE_DIR/src" dbonly
    : > "$CASE_DIR/notadir"
    if preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/notadir" 2>/dev/null; then rc=0; else rc=$?; fi
    assert_ne 0 "$rc" "preserve returns non-zero when lacylights.db (still present) cannot be copied"
}

# --- Preserve skips a side file the running backend deletes mid-copy ---
# The cp stub deletes lacylights.db-journal right before copying it, as a
# rollback-journal backend does after a write that lands between the -f test
# and the copy.
test_preserve_skips_file_that_vanishes_during_copy() {
    new_case "test_preserve_skips_file_that_vanishes_during_copy"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash"
    cp() {
        case "$*" in
            *"/lacylights.db-journal "*) rm -f "$CASE_DIR/src/lacylights.db-journal" ;;
        esac
        command cp "$@"
    }
    if out=$(preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash" 2>&1); then rc=0; else rc=$?; fi
    unset -f cp
    assert_eq 0 "$rc" "preserve returns 0 when a side file vanishes mid-copy"
    assert_absent "$CASE_DIR/stash/lacylights.db-journal" "vanished -journal not stashed"
    case "$out" in
        *"lacylights.db-journal disappeared during the copy; skipped"*) pass "vanished file is reported" ;;
        *) fail "vanished file is reported (output: $out)" ;;
    esac
    assert_file_content "$CASE_DIR/stash/lacylights.db" "db-main" "lacylights.db stashed"
    assert_file_content "$CASE_DIR/stash/lacylights.db-wal" "db-wal" "-wal stashed"
    assert_file "$CASE_DIR/stash/backups/$BAK1" "backups/ stashed after the skipped file"
}

# --- A failed copy that left a partial stash file, then lost its source,
# --- leaves nothing in the stash (restore must not bring back a truncated file)
test_preserve_drops_partial_copy_of_vanished_file() {
    new_case "test_preserve_drops_partial_copy_of_vanished_file"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash"
    cp() {
        case "$*" in
            *"/lacylights.db-journal "*)
                # e.g. ENOSPC partway through, then the backend deletes the journal
                printf 'trunc' > "$CASE_DIR/stash/lacylights.db-journal"
                rm -f "$CASE_DIR/src/lacylights.db-journal"
                return 1
                ;;
        esac
        command cp "$@"
    }
    if out=$(preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash" 2>&1); then rc=0; else rc=$?; fi
    unset -f cp
    assert_eq 0 "$rc" "preserve returns 0 when the failed file's source is gone"
    assert_absent "$CASE_DIR/stash/lacylights.db-journal" "partial -journal copy removed from the stash"
    assert_file_content "$CASE_DIR/stash/lacylights.db" "db-main" "lacylights.db stashed"
    mkdir -p "$CASE_DIR/dst"
    if restore_backend_db_state "$CASE_DIR/stash" "$CASE_DIR/dst"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "restore returns 0"
    assert_absent "$CASE_DIR/dst/lacylights.db-journal" "no truncated -journal restored"
}

# --- A vanished file's partial stash copy that cannot be removed aborts the
# --- preserve (a truncated file must never stay in the stash as a hot -journal)
test_preserve_fails_when_partial_copy_cannot_be_removed() {
    new_case "test_preserve_fails_when_partial_copy_cannot_be_removed"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash"
    cp() {
        case "$*" in
            *"/lacylights.db-journal "*)
                printf 'trunc' > "$CASE_DIR/stash/lacylights.db-journal"
                command rm -f "$CASE_DIR/src/lacylights.db-journal"
                return 1
                ;;
        esac
        command cp "$@"
    }
    # shellcheck disable=SC2032
    rm() {
        case "$*" in
            "-f "*"/stash/lacylights.db-journal") return 1 ;;
        esac
        command rm "$@"
    }
    if out=$(preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash" 2>&1); then rc=0; else rc=$?; fi
    unset -f cp rm
    assert_ne 0 "$rc" "preserve returns non-zero when the partial copy cannot be removed"
    assert_output_has "$out" "Failed to remove the partial copy $CASE_DIR/stash/lacylights.db-journal" "partial-copy removal failure is reported"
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

# --- Each failure branch on its own: only one copy (or the rm) fails, every
# --- other step succeeds. A cp/rm stub fails just that call.
# assert_output_has <output> <text> <message>
assert_output_has() {
    case "$1" in
        *"$2"*) pass "$3" ;;
        *) fail "$3 (output: $1)" ;;
    esac
}

test_preserve_fails_when_only_backups_copy_fails() {
    new_case "test_preserve_fails_when_only_backups_copy_fails"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash"
    cp() {
        case "$*" in
            "-a "*"/backups "*"/backups") return 1 ;;
        esac
        command cp "$@"
    }
    if out=$(preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash" 2>&1); then rc=0; else rc=$?; fi
    unset -f cp
    assert_ne 0 "$rc" "preserve returns non-zero when only the backups/ copy fails"
    assert_output_has "$out" "Failed to preserve $CASE_DIR/src/backups" "backups/ preserve failure is reported"
    assert_file_content "$CASE_DIR/stash/lacylights.db" "db-main" "DB files were copied before the failure"
}

# The stash stays writable here, so only the cp of a file that is still
# present fails: preserve must abort, not skip it as vanished.
test_preserve_fails_when_only_present_db_file_copy_fails() {
    new_case "test_preserve_fails_when_only_present_db_file_copy_fails"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash"
    cp() {
        case "$*" in
            "-p "*"/lacylights.db-wal "*) return 1 ;;
        esac
        command cp "$@"
    }
    if out=$(preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash" 2>&1); then rc=0; else rc=$?; fi
    unset -f cp
    assert_ne 0 "$rc" "preserve returns non-zero when only the -wal copy fails and -wal is still present"
    assert_output_has "$out" "Failed to preserve $CASE_DIR/src/lacylights.db-wal" "-wal preserve failure is reported"
}

test_restore_fails_when_only_db_file_copy_fails() {
    new_case "test_restore_fails_when_only_db_file_copy_fails"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash" "$CASE_DIR/dst"
    if preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "preserve returns 0"
    cp() {
        case "$*" in
            "-p "*"/lacylights.db-wal "*) return 1 ;;
        esac
        command cp "$@"
    }
    if out=$(restore_backend_db_state "$CASE_DIR/stash" "$CASE_DIR/dst" 2>&1); then rc=0; else rc=$?; fi
    unset -f cp
    assert_ne 0 "$rc" "restore returns non-zero when only the -wal copy fails"
    assert_output_has "$out" "Failed to restore $CASE_DIR/dst/lacylights.db-wal" "-wal restore failure is reported"
}

test_restore_fails_when_only_backups_rm_fails() {
    new_case "test_restore_fails_when_only_backups_rm_fails"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash" "$CASE_DIR/dst/backups"
    echo "stale" > "$CASE_DIR/dst/backups/stale.bak"
    if preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "preserve returns 0"
    # The stub only has to shadow the plain `rm -rf` inside
    # restore_backend_db_state; the sourced script's sudo/find/xargs rm calls
    # never run here.
    # shellcheck disable=SC2032
    rm() {
        case "$*" in
            "-rf "*"/dst/backups") return 1 ;;
        esac
        command rm "$@"
    }
    if out=$(restore_backend_db_state "$CASE_DIR/stash" "$CASE_DIR/dst" 2>&1); then rc=0; else rc=$?; fi
    unset -f rm
    assert_ne 0 "$rc" "restore returns non-zero when only the old backups/ cannot be removed"
    assert_output_has "$out" "Failed to remove $CASE_DIR/dst/backups before restore" "backups/ removal failure is reported"
    assert_absent "$CASE_DIR/dst/backups/backups" "no nested backups/backups after the failed removal"
}

test_restore_fails_when_only_backups_copy_fails() {
    new_case "test_restore_fails_when_only_backups_copy_fails"
    local out
    make_src "$CASE_DIR/src" all
    mkdir -p "$CASE_DIR/stash" "$CASE_DIR/dst"
    if preserve_backend_db_state "$CASE_DIR/src" "$CASE_DIR/stash"; then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "preserve returns 0"
    cp() {
        case "$*" in
            "-a "*"/backups "*"/backups") return 1 ;;
        esac
        command cp "$@"
    }
    if out=$(restore_backend_db_state "$CASE_DIR/stash" "$CASE_DIR/dst" 2>&1); then rc=0; else rc=$?; fi
    unset -f cp
    assert_ne 0 "$rc" "restore returns non-zero when only the backups/ copy fails"
    assert_output_has "$out" "Failed to restore $CASE_DIR/dst/backups" "backups/ restore failure is reported"
    assert_file_content "$CASE_DIR/dst/lacylights.db" "db-main" "DB files were restored before the failure"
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
    local out copy fake_root
    # shellcheck disable=SC2016 # $1 is expanded by the inner bash
    if out=$(bash -c 'source "$1"; echo sourced-ok' _ "$SCRIPT" 2>&1); then rc=0; else rc=$?; fi
    assert_eq 0 "$rc" "sourcing exits 0"
    assert_eq "sourced-ok" "$out" "sourcing does not run main"
    # Execute a copy rooted in a temp dir: main creates the log dir and logs
    # the error, and must never touch the host's /opt/lacylights.
    fake_root="$CASE_DIR/root"
    copy="$CASE_DIR/update-repos.sh"
    sed "s|^LACYLIGHTS_ROOT=\"/opt/lacylights\"\$|LACYLIGHTS_ROOT=\"$fake_root\"|" "$SCRIPT" > "$copy"
    if grep -qx "LACYLIGHTS_ROOT=\"$fake_root\"" "$copy"; then
        pass "test copy is rooted in the temp dir"
    else
        fail "test copy is rooted in the temp dir (LACYLIGHTS_ROOT line not found)"
        return
    fi
    if out=$(bash "$copy" __no_such_command__ 2>&1); then rc=0; else rc=$?; fi
    assert_ne 0 "$rc" "executing with an unknown command exits non-zero"
    case "$out" in
        *"Unknown command: __no_such_command__"*) pass "executing runs main" ;;
        *) fail "executing runs main (output: $out)" ;;
    esac
    if grep -q "ERROR: Unknown command: __no_such_command__" "$fake_root/logs/update.log" 2>/dev/null; then
        pass "main logs to the temp root"
    else
        fail "main logs to the temp root"
    fi
}

# --- update_repo / restore_from_backup on a re-rooted copy of the script ---
#
# The tests below run the real functions in a subshell, on a copy of the script
# with every /opt/lacylights replaced by a temp dir. Network, systemd, sudo and
# chown are stubs. Nothing touches the host.

OLD_MTIME_STAMP=202001010000
# Optional function run in the subshell just before the tested command: it can
# change the install, or replace a command with one that fails.
GO_UPDATE_HOOK=""
# "fail" makes the OLD binary fail at once when it is started.
OLD_START=ok

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# Portable mtime in epoch seconds: GNU stat, then BSD stat.
mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }

# make_install <real|symlink> <payload>
# Builds a Pi install in $ROOT, a go release holding <payload> in $CASE_DIR/dist
# and the re-rooted script. Returns 1 (and fails the test) if the copy could
# still touch /opt/lacylights.
make_install() {
    local layout="$1" payload="$2" sha
    ROOT="$CASE_DIR/root"
    EVENTS="$CASE_DIR/events"
    COPY="$CASE_DIR/update-repos.sh"
    BACKEND_BIN="$ROOT/backend/lacylights-server"
    # Seen by the stubs, which run inside the sourced copy
    STATE_DIR="$CASE_DIR/state"
    mkdir -p "$CASE_DIR/tmp" "$CASE_DIR/dist" "$STATE_DIR" \
        "$ROOT/repos" "$ROOT/logs" "$ROOT/backend"
    : > "$EVENTS"

    # The script uses the path as a regex too, so only plain characters and "."
    case "$ROOT" in
        *[!A-Za-z0-9/._-]*)
            fail "temp root has characters the re-rooted copy cannot use: $ROOT"
            return 1
            ;;
    esac
    sed "s|/opt/lacylights|$ROOT|g" "$SCRIPT" > "$COPY"
    if grep -q "/opt/lacylights" "$COPY"; then
        fail "re-rooted copy has no /opt/lacylights left"
        return 1
    fi

    # The running install: OLD, mode 775, a fixed old mtime
    printf OLD > "$BACKEND_BIN"
    chmod 775 "$BACKEND_BIN"
    touch -t "$OLD_MTIME_STAMP" "$BACKEND_BIN" "$CASE_DIR/ref"
    echo v1.0.0 > "$ROOT/backend/.lacylights-version"
    if [ "$layout" = symlink ]; then
        ln -s "$ROOT/backend" "$ROOT/repos/lacylights-go"
    else
        mkdir "$ROOT/repos/lacylights-go"
        cp -p "$BACKEND_BIN" "$ROOT/repos/lacylights-go/lacylights-server"
    fi

    # The release: a flat archive with one platform binary
    printf '%s' "$payload" > "$CASE_DIR/dist/lacylights-linux-arm64"
    chmod 755 "$CASE_DIR/dist/lacylights-linux-arm64"
    tar -czf "$CASE_DIR/dist/go.tar.gz" -C "$CASE_DIR/dist" lacylights-linux-arm64
    sha=$(sha256_of "$CASE_DIR/dist/go.tar.gz")
    printf '{"version":"9.9.9","platforms":[{"os":"linux","arch":"arm64","url":"https://dist.invalid/go.tar.gz","sha256":"%s"}]}' \
        "$sha" > "$CASE_DIR/dist/go.json"

    # The fake units. "running" is the binary content at the last start.
    echo active > "$STATE_DIR/lacylights.state"
    echo 100 > "$STATE_DIR/lacylights.pid"
    echo 0 > "$STATE_DIR/lacylights.polls"
    printf OLD > "$STATE_DIR/lacylights.running"
    echo active > "$STATE_DIR/lacylights-frontend.state"
    echo 200 > "$STATE_DIR/lacylights-frontend.pid"
    printf fe > "$STATE_DIR/lacylights-frontend.running"
}

# Replaces every command that would leave the temp dir. State is kept in files
# because the script also calls the stubs from $(...) subshells.
# shellcheck disable=SC2317,SC2329 # called by the sourced copy
install_stubs() {
    mktemp() { command mktemp -d "$CASE_DIR/tmp/XXXXXX"; }
    sudo() {
        [ "${1:-}" != "-n" ] || shift
        "$@"
    }
    sleep() { echo "sleep $*" >> "$EVENTS"; }
    # shellcheck disable=SC2032
    chown() { echo "chown $*" >> "$EVENTS"; }
    # Logs what the file held at that moment
    # shellcheck disable=SC2032
    sync() { echo "sync $* $(cat "$1" 2>/dev/null || true)" >> "$EVENTS"; }
    get_current_platform() { echo "linux:arm64"; }
    curl() {
        local out="" url="" args="$*"
        while [ $# -gt 0 ]; do
            case "$1" in
                -o) out="$2"; shift 2 ;;
                --noproxy|--max-time) shift 2 ;;
                -*) shift ;;
                *) url="$1"; shift ;;
            esac
        done
        case "$url" in
            */health)
                echo "health $url" >> "$EVENTS"
                echo "health-args $args" >> "$EVENTS"
                [ "$(cat "$STATE_DIR/lacylights.state")" = active ] || return 22
                case "$(cat "$STATE_DIR/lacylights.running")" in
                    OLD|NEW-OK|NEW-RECOVER) return 0 ;;
                esac
                return 22
                ;;
            */9.9.9.json) command cp "$CASE_DIR/dist/go.json" "$out" ;;
            */go.tar.gz) command cp "$CASE_DIR/dist/go.tar.gz" "$out" ;;
            *) echo "stub curl: unexpected url $url" >&2; return 22 ;;
        esac
    }
    # shellcheck disable=SC2032
    systemctl() {
        local verb="$1" unit="" quiet="" state_file state arg
        echo "systemctl $*" >> "$EVENTS"
        shift
        for arg in "$@"; do
            case "$arg" in
                --quiet) quiet=1 ;;
                lacylights|lacylights-frontend) unit="$arg" ;;
            esac
        done
        if [ -z "$unit" ]; then
            echo "stub systemctl: unexpected call $verb $*" >&2
            return 1
        fi
        state_file="$STATE_DIR/$unit.state"
        state=$(cat "$state_file")
        case "$verb" in
            start) stub_start_unit "$unit" ;;
            stop)
                # systemd leaves a failed unit failed
                if [ "$state" != failed ]; then
                    echo inactive > "$state_file"
                    echo 0 > "$STATE_DIR/$unit.pid"
                fi
                ;;
            reset-failed) [ "$state" != failed ] || echo inactive > "$state_file" ;;
            is-active)
                stub_poll_unit "$unit"
                state=$(cat "$state_file")
                [ -n "$quiet" ] || echo "$state"
                [ "$state" = active ]
                ;;
            show)
                [ "$(cat "$STATE_DIR/$unit.running")" != NEW-NOPID ] || return 1
                cat "$STATE_DIR/$unit.pid"
                # NEW-LOOP is a new process on every look
                if [ "$(cat "$STATE_DIR/$unit.running")" = NEW-LOOP ]; then
                    echo $(($(cat "$STATE_DIR/$unit.pid") + 1)) > "$STATE_DIR/$unit.pid"
                fi
                ;;
            *) echo "stub systemctl: unexpected call $verb $*" >&2; return 1 ;;
        esac
    }
    # Decides by the content of the binary that the unit would run
    stub_start_unit() {
        local unit="$1" content="" result=active
        if [ "$(cat "$STATE_DIR/$unit.state")" = failed ]; then
            echo "stub systemctl: $unit hit its start limit" >&2
            return 1
        fi
        if [ "$unit" = lacylights ]; then
            content=$(cat "$BACKEND_BIN" 2>/dev/null || true)
            printf '%s' "$content" > "$STATE_DIR/$unit.running"
            case "$content" in
                NEW-CRASH) result=failed ;;
                NEW-RECOVER) result=activating ;;
                OLD) [ "$OLD_START" != fail ] || result=failed ;;
            esac
        fi
        echo 0 > "$STATE_DIR/$unit.polls"
        echo "$result" > "$STATE_DIR/$unit.state"
        if [ "$result" = active ]; then
            echo 300 > "$STATE_DIR/$unit.pid"
        else
            echo 0 > "$STATE_DIR/$unit.pid"
        fi
    }
    # Called by is-active: payloads whose state changes while they are watched.
    # Counts the calls since the last start; a stopped or failed unit stays so.
    stub_poll_unit() {
        local unit="$1" polls state running
        [ "$unit" = lacylights ] || return 0
        state=$(cat "$STATE_DIR/$unit.state")
        case "$state" in
            active|activating) ;;
            *) return 0 ;;
        esac
        polls=$(($(cat "$STATE_DIR/$unit.polls") + 1))
        echo "$polls" > "$STATE_DIR/$unit.polls"
        running=$(cat "$STATE_DIR/$unit.running")
        case "$running" in
            # Check <n> is not active, the others are (same PID)
            NEW-BAD-AT-*) if [ "$polls" -eq "${running##*-}" ]; then state=activating; else state=active; fi ;;
            # Active on every check, a new process from check <n> on
            NEW-PID-AT-*) [ "$polls" -lt "${running##*-}" ] || echo 301 > "$STATE_DIR/$unit.pid" ;;
            # Up for 4 checks, then RestartSec=10: not active for 5 checks
            NEW-CYCLE)
                if [ $((polls % 9)) -ge 1 ] && [ $((polls % 9)) -le 4 ]; then
                    state=active
                    echo $((300 + polls / 9)) > "$STATE_DIR/$unit.pid"
                else
                    state=activating
                fi
                ;;
            NEW-LATECRASH)
                case "$polls" in
                    1) state=active ;;
                    2) state=activating ;;
                    *) state=failed ;;
                esac
                ;;
            NEW-FLAP) if [ $((polls % 2)) -eq 1 ]; then state=active; else state=activating; fi ;;
            NEW-RECOVER)
                if [ "$polls" -gt 1 ]; then
                    state=active
                    echo 300 > "$STATE_DIR/$unit.pid"
                fi
                ;;
        esac
        echo "$state" > "$STATE_DIR/$unit.state"
    }
}

# run_rerooted <function> <args...>: runs a function of the re-rooted copy.
# Sets RC and OUT, and clears GO_UPDATE_HOOK.
run_rerooted() {
    rm -f "$CASE_DIR/rc"
    (
        umask 022
        # shellcheck source=/dev/null
        source "$COPY"
        install_stubs
        [ -z "$GO_UPDATE_HOOK" ] || "$GO_UPDATE_HOOK"
        # Called from "if", like main does
        if "$@"; then echo 0; else echo "$?"; fi > "$CASE_DIR/rc" 2> "$CASE_DIR/out"
    ) 2> "$CASE_DIR/harness-errors" || true
    if [ -s "$CASE_DIR/rc" ]; then
        RC=$(tail -n 1 "$CASE_DIR/rc")
    else
        RC="died: $(cat "$CASE_DIR/harness-errors" "$CASE_DIR/out" 2>/dev/null || true)"
    fi
    OUT=$(cat "$CASE_DIR/out" 2>/dev/null || true)
    GO_UPDATE_HOOK=""
}

# run_go_update <real|symlink> <payload>: a go update from v1.0.0 to v9.9.9.
run_go_update() {
    make_install "$1" "$2" || return 1
    run_rerooted update_repo lacylights-go v9.9.9
    assert_empty_dir "$CASE_DIR/tmp" "no temp dirs left behind"
}

# assert_events_in_order <message> <line>...: each line appears in the events
# log, after the one before it.
assert_events_in_order() {
    local message="$1" line event
    shift
    while IFS= read -r event; do
        [ $# -gt 0 ] || break
        [ "$event" != "$1" ] || shift
    done < "$EVENTS"
    if [ $# -eq 0 ]; then
        pass "$message"
    else
        line="$1"
        fail "$message (missing or too early: '$line'; events: $(tr '\n' ';' < "$EVENTS"))"
    fi
}

assert_no_event() {
    local event="$1" message="$2"
    if grep -qxF "$event" "$EVENTS"; then
        fail "$message (found '$event')"
    else
        pass "$message"
    fi
}

assert_unit_runs() {
    assert_eq "active $1" \
        "$(cat "$STATE_DIR/lacylights.state") $(cat "$STATE_DIR/lacylights.running")" "$2"
}

assert_output_lacks() {
    case "$1" in
        *"$2"*) fail "$3 (output: $1)" ;;
        *) pass "$3" ;;
    esac
}

# A crash-looping new binary: the old one is back and running.
check_go_rollback_restores_old_binary() {
    local layout="$1"
    run_go_update "$layout" NEW-CRASH || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
    assert_eq 775 "$(mode_of "$BACKEND_BIN")" "old binary keeps mode 775"
    assert_eq "$(mtime_of "$CASE_DIR/ref")" "$(mtime_of "$BACKEND_BIN")" "old binary keeps its mtime"
    assert_absent "$BACKEND_BIN.prev" "saved binary was renamed back"
    # The deploy step logs the same chown before the first start
    assert_events_in_order "rollback stops the service, then sets the owner, then starts it" \
        "systemctl start lacylights" \
        "systemctl stop lacylights" \
        "chown lacylights:lacylights $BACKEND_BIN" \
        "systemctl start lacylights"
    assert_events_in_order "a stop follows the first start" \
        "systemctl start lacylights" "systemctl stop lacylights"
    assert_unit_runs OLD "service runs the old binary"
    assert_file_content "$ROOT/backend/.lacylights-version" v1.0.0 "version file is unchanged"
    assert_output_has "$OUT" "lacylights-go restored from backup" "rollback success is reported"
    if [ "$layout" = symlink ]; then
        if [ -L "$ROOT/repos/lacylights-go" ]; then
            assert_eq "$ROOT/backend" "$(readlink "$ROOT/repos/lacylights-go")" "repos/lacylights-go links to backend again"
        else
            fail "repos/lacylights-go is a symlink again"
        fi
    else
        assert_file_content "$ROOT/repos/lacylights-go/lacylights-server" OLD "repos/lacylights-go holds the old binary"
    fi
}

test_go_rollback_restores_old_binary_real_dir() {
    new_case "test_go_rollback_restores_old_binary_real_dir"
    check_go_rollback_restores_old_binary real
}

test_go_rollback_restores_old_binary_symlink() {
    new_case "test_go_rollback_restores_old_binary_symlink"
    check_go_rollback_restores_old_binary symlink
}

test_go_update_success_keeps_prev() {
    local layout
    for layout in real symlink; do
        new_case "test_go_update_success_keeps_prev_$layout"
        run_go_update "$layout" NEW-OK || continue
        assert_eq 0 "$RC" "update_repo returns 0"
        assert_file_content "$BACKEND_BIN" NEW-OK "new binary is in backend/"
        assert_file_content "$BACKEND_BIN.prev" OLD "old binary is kept as .prev"
        assert_eq 775 "$(mode_of "$BACKEND_BIN.prev" 2>/dev/null || true)" ".prev keeps mode 775"
        assert_file_content "$ROOT/backend/.lacylights-version" v9.9.9 "version file is updated"
        assert_unit_runs NEW-OK "service runs the new binary"
    done
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_log_binary_copy() {
    # shellcheck disable=SC2032
    cp() {
        case "$*" in
            *" $BACKEND_BIN") echo "copy to $BACKEND_BIN" >> "$EVENTS" ;;
        esac
        command cp "$@"
    }
}

# A power cut after the new binary is copied must not lose the saved one.
test_go_update_flushes_prev_before_copy() {
    new_case "test_go_update_flushes_prev_before_copy"
    GO_UPDATE_HOOK=hook_log_binary_copy
    run_go_update real NEW-OK || return 0
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_events_in_order "the whole saved binary is flushed, then the new one is copied" \
        "sync $BACKEND_BIN.prev OLD" \
        "copy to $BACKEND_BIN"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failing_sync() {
    # shellcheck disable=SC2032
    sync() { return 1; }
}

test_go_update_continues_when_flush_fails() {
    new_case "test_go_update_continues_when_flush_fails"
    GO_UPDATE_HOOK=hook_failing_sync
    run_go_update real NEW-OK || return 0
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_file_content "$BACKEND_BIN" NEW-OK "new binary is in backend/"
    assert_file_content "$BACKEND_BIN.prev" OLD "old binary is kept as .prev"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_stale_prev_and_failing_mv() {
    printf STALE > "$BACKEND_BIN.prev"
    # shellcheck disable=SC2032
    mv() {
        case "$*" in
            */extract" "*) return 1 ;;
        esac
        command mv "$@"
    }
}

# A .prev from an earlier update must not replace the current binary.
test_go_rollback_ignores_stale_prev() {
    new_case "test_go_rollback_ignores_stale_prev"
    GO_UPDATE_HOOK=hook_stale_prev_and_failing_mv
    run_go_update real NEW-OK || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_output_has "$OUT" "Failed to move extracted files" "the update failed before the save"
    assert_file_content "$BACKEND_BIN" OLD "current binary stays"
    assert_file_content "$BACKEND_BIN.prev" STALE "leftover .prev is untouched"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_prev_is_symlink() {
    printf VICTIM > "$CASE_DIR/victim"
    ln -s "$CASE_DIR/victim" "$BACKEND_BIN.prev"
}

test_go_update_replaces_stale_prev() {
    new_case "test_go_update_replaces_stale_prev"
    GO_UPDATE_HOOK=hook_prev_is_symlink
    run_go_update real NEW-OK || return 0
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_file_content "$CASE_DIR/victim" VICTIM "the link target is unchanged"
    if [ -L "$BACKEND_BIN.prev" ]; then
        fail ".prev is a regular file"
    else
        pass ".prev is a regular file"
    fi
    assert_file_content "$BACKEND_BIN.prev" OLD ".prev holds the old binary"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failing_backup_extract() {
    # shellcheck disable=SC2032
    tar() {
        case "$*" in
            "-xzf $ROOT/backups/"*) return 1 ;;
        esac
        command tar "$@"
    }
}

test_go_rollback_survives_bad_tarball() {
    new_case "test_go_rollback_survives_bad_tarball"
    GO_UPDATE_HOOK=hook_failing_backup_extract
    run_go_update real NEW-CRASH || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_output_has "$OUT" "Failed to restore from backup" "the tarball failure is reported"
    assert_output_lacks "$OUT" "restored from backup" "no success line"
    assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
    assert_unit_runs OLD "service runs the old binary"
}

# The backup is there when the update starts and gone before the rollback.
# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_backup_vanishes() {
    # shellcheck disable=SC2032
    cp() {
        command cp "$@" || return 1
        case "$*" in
            *" $BACKEND_BIN") rm -f "$ROOT"/backups/*.tar.gz ;;
        esac
    }
}

test_go_rollback_survives_missing_tarball() {
    local layout
    for layout in real symlink; do
        new_case "test_go_rollback_survives_missing_tarball_$layout"
        GO_UPDATE_HOOK=hook_backup_vanishes
        run_go_update "$layout" NEW-CRASH || continue
        assert_eq 1 "$RC" "update_repo returns 1"
        assert_output_has "$OUT" "Backup file not found" "the missing tarball is reported"
        assert_output_lacks "$OUT" "restored from backup" "no success line"
        assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
        assert_unit_runs OLD "service runs the old binary"
    done
}

# The tarball is gone and one step of the update fails, so the rollback fails too.
# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failed_db_restore_and_no_tarball() {
    restore_backend_db_state() {
        rm -f "$ROOT"/backups/*.tar.gz
        return 1
    }
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failed_extract_move_and_no_tarball() {
    # shellcheck disable=SC2032
    mv() {
        case "$*" in
            *"/extract $ROOT/repos/"*)
                rm -f "$ROOT"/backups/*.tar.gz
                return 1
                ;;
        esac
        command mv "$@"
    }
}

# The backend runs again after a failed rollback: it must be stopped before any
# database file is copied back by hand.
test_failed_rollback_says_stop_first() {
    local hook
    for hook in hook_failed_db_restore_and_no_tarball hook_failed_extract_move_and_no_tarball; do
        new_case "test_failed_rollback_says_stop_first_$hook"
        # Not run_go_update: the saved copy is kept in a temp dir on purpose
        make_install real NEW-OK || continue
        GO_UPDATE_HOOK="$hook"
        run_rerooted update_repo lacylights-go v9.9.9
        assert_eq 1 "$RC" "update_repo returns 1"
        assert_unit_runs OLD "service runs the old binary"
        assert_output_has "$OUT" \
            "restore it by hand (first run: sudo systemctl stop lacylights). The preserved" \
            "the message says to stop the service first"
    done
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_rollback_stop_fails() {
    eval "stub_$(declare -f systemctl)"
    # shellcheck disable=SC2032
    systemctl() {
        # The first stop belongs to the update; the new binary is in place later
        if [ "$*" = "stop lacylights" ] && [ "$(cat "$BACKEND_BIN")" = NEW-LOOP ]; then
            return 1
        fi
        stub_systemctl "$@"
    }
}

test_go_rollback_warns_when_stop_fails() {
    new_case "test_go_rollback_warns_when_stop_fails"
    GO_UPDATE_HOOK=hook_rollback_stop_fails
    run_go_update real NEW-LOOP || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
    assert_output_has "$OUT" "Could not stop lacylights" "the failed stop is reported"
    assert_output_has "$OUT" "run: sudo systemctl restart lacylights" "the fix is printed"

    new_case "test_go_rollback_warns_when_stop_fails_not"
    run_go_update real NEW-LOOP || return 0
    assert_output_lacks "$OUT" "Could not stop lacylights" "no warning when the stop works"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_partial_binary_copy() {
    # shellcheck disable=SC2032
    cp() {
        case "$*" in
            *" $BACKEND_BIN") printf NE > "$BACKEND_BIN"; return 1 ;;
        esac
        command cp "$@"
    }
}

test_go_rollback_after_partial_binary_copy() {
    new_case "test_go_rollback_after_partial_binary_copy"
    GO_UPDATE_HOOK=hook_partial_binary_copy
    run_go_update real NEW-OK || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_output_has "$OUT" "Failed to copy binary to backend directory" "the failed copy is reported"
    assert_file_content "$BACKEND_BIN" OLD "old binary replaces the half-written one"
    assert_unit_runs OLD "service runs the old binary"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failing_save() {
    # shellcheck disable=SC2032
    cp() {
        case "$*" in
            *" $BACKEND_BIN.prev") printf OL > "$BACKEND_BIN.prev"; return 1 ;;
        esac
        command cp "$@"
    }
}

test_go_update_aborts_when_stash_fails() {
    new_case "test_go_update_aborts_when_stash_fails"
    GO_UPDATE_HOOK=hook_failing_save
    run_go_update real NEW-OK || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_output_has "$OUT" "Failed to save $BACKEND_BIN as $BACKEND_BIN.prev" "the failed save is reported"
    assert_file_content "$BACKEND_BIN" OLD "current binary stays"
    assert_absent "$BACKEND_BIN.prev" "partial .prev is removed"
    assert_unit_runs OLD "service runs the old binary"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_prev_is_directory() {
    mkdir "$BACKEND_BIN.prev"
}

# rm -f cannot remove a directory: that counts as a failed save.
test_go_update_aborts_when_old_prev_cannot_be_removed() {
    new_case "test_go_update_aborts_when_old_prev_cannot_be_removed"
    GO_UPDATE_HOOK=hook_prev_is_directory
    run_go_update real NEW-OK || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_output_has "$OUT" "Failed to save $BACKEND_BIN as $BACKEND_BIN.prev" "the failed save is reported"
    assert_file_content "$BACKEND_BIN" OLD "current binary stays"
    assert_empty_dir "$BACKEND_BIN.prev" "nothing was copied into the directory"
    assert_unit_runs OLD "service runs the old binary"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failing_binary_restore() {
    # shellcheck disable=SC2032
    mv() {
        case "$*" in
            "-f $BACKEND_BIN.prev "*) return 1 ;;
        esac
        command mv "$@"
    }
}

test_go_rollback_reports_failed_binary_restore() {
    new_case "test_go_rollback_reports_failed_binary_restore"
    GO_UPDATE_HOOK=hook_failing_binary_restore
    run_go_update real NEW-CRASH || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_output_has "$OUT" "sudo mv $BACKEND_BIN.prev $BACKEND_BIN" "the manual fix is printed"
    assert_file_content "$BACKEND_BIN.prev" OLD "saved binary is still there"
    assert_output_lacks "$OUT" "restored from backup" "no success line"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failing_chmod() {
    # shellcheck disable=SC2032
    chmod() { return 1; }
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failing_chown() {
    # shellcheck disable=SC2032
    chown() { return 1; }
}

# check_printed_fix <step> <hook> <command>: when <step> of the restore fails, the
# printed commands are <command> (@BIN@ is the backend binary), then reset-failed,
# then restart.
check_printed_fix() {
    local step="$1" hook="$2" command="$3"
    new_case "test_failed_binary_restore_prints_full_fix_$step"
    make_install real NEW-OK || return 0
    printf OLD > "$BACKEND_BIN.prev"
    GO_UPDATE_HOOK="$hook"
    run_rerooted restore_backend_binary "$BACKEND_BIN.prev" "$BACKEND_BIN"
    assert_eq 1 "$RC" "failed $step returns 1"
    assert_output_has "$OUT" \
        "run: ${command//@BIN@/$BACKEND_BIN} && sudo systemctl reset-failed lacylights && sudo systemctl restart lacylights" \
        "failed $step: the printed fix resets the start limit before the restart"
}

test_failed_binary_restore_prints_full_fix() {
    check_printed_fix mv hook_failing_binary_restore "sudo mv @BIN@.prev @BIN@"
    check_printed_fix chmod hook_failing_chmod "sudo chmod +x @BIN@"
    check_printed_fix chown hook_failing_chown "sudo chown lacylights:lacylights @BIN@"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_no_old_binary() {
    rm -f "$BACKEND_BIN"
    printf STALE > "$BACKEND_BIN.prev"
}

test_go_rollback_without_old_binary() {
    new_case "test_go_rollback_without_old_binary"
    GO_UPDATE_HOOK=hook_no_old_binary
    run_go_update real NEW-CRASH || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_absent "$BACKEND_BIN.prev" "stale .prev is removed"
    assert_ne STALE "$(cat "$BACKEND_BIN" 2>/dev/null || true)" "stale .prev is not restored"
    assert_output_has "$OUT" "No existing backend binary to save" "the missing safety net is reported"
}

# The fe rollback keeps its order and results: it starts the service only after
# a successful restore. (Passes before the go change too: guards the refactor.)
test_fe_rollback_unchanged() {
    new_case "test_fe_rollback_unchanged_missing"
    make_install real NEW-OK || return 0
    run_rerooted restore_from_backup "$CASE_DIR/missing.tar.gz" lacylights-fe
    assert_eq 1 "$RC" "missing backup returns 1"
    assert_output_has "$OUT" "Backup file not found" "missing backup is reported"
    assert_no_event "systemctl stop lacylights-frontend" "missing backup: no stop"
    assert_no_event "systemctl start lacylights-frontend" "missing backup: no start"

    new_case "test_fe_rollback_unchanged_bad"
    make_install real NEW-OK || return 0
    echo "not a tarball" > "$CASE_DIR/bad.tar.gz"
    run_rerooted restore_from_backup "$CASE_DIR/bad.tar.gz" lacylights-fe
    assert_eq 1 "$RC" "bad backup returns 1"
    assert_events_in_order "bad backup: the service is stopped" "systemctl stop lacylights-frontend"
    assert_no_event "systemctl start lacylights-frontend" "bad backup: no start"

    # A good backup, with the service already stopped
    new_case "test_fe_rollback_unchanged_good"
    make_install real NEW-OK || return 0
    mkdir -p "$CASE_DIR/src/lacylights-fe"
    echo fe-old > "$CASE_DIR/src/lacylights-fe/marker"
    tar -czf "$CASE_DIR/good.tar.gz" -C "$CASE_DIR/src" lacylights-fe
    echo inactive > "$STATE_DIR/lacylights-frontend.state"
    run_rerooted restore_from_backup "$CASE_DIR/good.tar.gz" lacylights-fe
    assert_eq 0 "$RC" "good backup returns 0"
    assert_file_content "$ROOT/repos/lacylights-fe/marker" fe-old "good backup is restored"
    assert_no_event "systemctl stop lacylights-frontend" "inactive service is not stopped"
    assert_events_in_order "good backup: the service is started" "systemctl start lacylights-frontend"
    assert_output_has "$OUT" "lacylights-fe restored from backup" "success is reported"
}

# is-active calls between the update's start and the rollback's stop
count_polls_before_rollback() {
    awk '$0 == "systemctl start lacylights" { on = 1 }
        on && $0 == "systemctl stop lacylights" { exit }
        on && /^systemctl is-active/ { n++ }
        END { print n + 0 }' "$EVENTS"
}

# Active on the first look, then crashed for good: the wait ends early.
test_go_rollback_on_late_crash() {
    local layout polls
    for layout in real symlink; do
        new_case "test_go_rollback_on_late_crash_$layout"
        run_go_update "$layout" NEW-LATECRASH || continue
        assert_eq 1 "$RC" "update_repo returns 1"
        assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
        assert_unit_runs OLD "service runs the old binary"
        assert_output_has "$OUT" "lacylights failed to start" "the failed start is reported"
        polls=$(count_polls_before_rollback)
        if [ "$polls" -lt 10 ]; then
            pass "a failed unit ends the wait early"
        else
            fail "a failed unit ends the wait early ($polls polls)"
        fi
    done
}

# Active on every look, but a new process each time.
test_go_rollback_on_restart_loop() {
    new_case "test_go_rollback_on_restart_loop"
    run_go_update real NEW-LOOP || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
    assert_unit_runs OLD "service runs the old binary"
    assert_output_has "$OUT" "lacylights did not stay up after 60 checks" "the restart loop is reported"
}

# Same process ID on every active look, but not active on every look.
test_go_rollback_on_flapping_unit() {
    new_case "test_go_rollback_on_flapping_unit"
    run_go_update real NEW-FLAP || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
    assert_unit_runs OLD "service runs the old binary"
    assert_output_has "$OUT" "lacylights did not stay up after 60 checks" "the flapping unit is reported"
}

# A long first migration: up the whole time, not listening yet.
test_go_update_accepts_slow_but_stable_backend() {
    new_case "test_go_update_accepts_slow_but_stable_backend"
    run_go_update real NEW-SLOW || return 0
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_file_content "$BACKEND_BIN" NEW-SLOW "new binary stays"
    assert_unit_runs NEW-SLOW "service runs the new binary"
    assert_file_content "$ROOT/backend/.lacylights-version" v9.9.9 "version file is updated"
    assert_output_has "$OUT" "lacylights is running but did not answer http://127.0.0.1:4000/health yet" "the missing answer is a warning"
    assert_eq 60 "$(grep -c '^health http' "$EVENTS" || true)" "health is asked 60 times"
    assert_eq 60 "$(grep -c '^sleep 2$' "$EVENTS" || true)" "the checks are 2 seconds apart"
    assert_events_in_order "curl fails on HTTP errors, uses no proxy and has a time limit" \
        "health-args -sf --noproxy * --max-time 2 -o /dev/null http://127.0.0.1:4000/health"
}

# Seconds waited in the checks after check <n>, up to the decision. Counts the
# real sleep arguments.
seconds_after_check() {
    awk -v n="$1" '$0 == "systemctl start lacylights" { on = 1 }
        on && $1 == "sleep" && polls >= n { total += $2 }
        on && /^systemctl is-active/ { polls++ }
        END { print total + 0 }' "$EVENTS"
}

# check_backend_is_kept <payload>: no answer, but the last 30 checks are good.
check_backend_is_kept() {
    new_case "test_go_update_keeps_$1"
    run_go_update real "$1" || return 1
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_file_content "$BACKEND_BIN" "$1" "new binary stays"
    assert_unit_runs "$1" "service runs the new binary"
    assert_output_has "$OUT" "lacylights is running but did not answer http://127.0.0.1:4000/health yet" "the missing answer is a warning"
    assert_file_content "$ROOT/backend/.lacylights-version" v9.9.9 "version file is updated"
}

# check_backend_is_rolled_back <payload>: no answer, and not 30 good checks.
check_backend_is_rolled_back() {
    new_case "test_go_update_rolls_back_$1"
    run_go_update real "$1" || return 1
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
    assert_unit_runs OLD "service runs the old binary"
    assert_output_has "$OUT" "lacylights did not stay up after 60 checks" "the unstable backend is reported"
    assert_file_content "$ROOT/backend/.lacylights-version" v1.0.0 "version file is unchanged"
}

# One early restart or bad check, then at least 30 good checks in a row.
test_go_update_keeps_backend_after_early_restart() {
    local seconds
    check_backend_is_kept NEW-BAD-AT-1 || return 0
    check_backend_is_kept NEW-PID-AT-2 || return 0
    # The latest that is still kept: checks 31 to 60 saw the same process
    check_backend_is_kept NEW-PID-AT-31 || return 0
    check_backend_is_kept NEW-BAD-AT-30 || return 0
    seconds=$(seconds_after_check 30)
    if [ "$seconds" -ge 60 ]; then
        pass "the 30 good checks take at least a minute"
    else
        fail "the 30 good checks take at least a minute ($seconds seconds)"
    fi
}

# A restart or bad check inside the last 30 checks.
test_go_rollback_on_late_restart() {
    check_backend_is_rolled_back NEW-BAD-AT-31 || return 0
    check_backend_is_rolled_back NEW-BAD-AT-60 || return 0
    check_backend_is_rolled_back NEW-PID-AT-32 || return 0
    check_backend_is_rolled_back NEW-PID-AT-60 || return 0
}

# A crash loop at the speed of the real unit.
test_go_rollback_on_slow_restart_loop() {
    check_backend_is_rolled_back NEW-CYCLE || return 0
}

# No check got a process ID, so none saw the same process.
test_go_rollback_without_process_id() {
    check_backend_is_rolled_back NEW-NOPID || return 0
}

# A healthy backend is ready at the first check: no 30 checks needed.
test_go_update_healthy_backend_is_ready_at_once() {
    new_case "test_go_update_healthy_backend_is_ready_at_once"
    run_go_update real NEW-OK || return 0
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_eq 1 "$(grep -c '^health http' "$EVENTS" || true)" "health is asked once"
    assert_output_has "$OUT" "lacylights service started successfully" "the healthy start is reported"
    assert_output_lacks "$OUT" "did not answer" "no warning"
}

# One bad look, then healthy: no rollback.
test_go_update_accepts_backend_that_recovers() {
    new_case "test_go_update_accepts_backend_that_recovers"
    run_go_update real NEW-RECOVER || return 0
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_file_content "$BACKEND_BIN" NEW-RECOVER "new binary stays"
    assert_output_has "$OUT" "lacylights service started successfully" "the healthy start is reported"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_old_binary_fails() {
    OLD_START=fail
}

test_go_rollback_reports_backend_still_down() {
    new_case "test_go_rollback_reports_backend_still_down"
    GO_UPDATE_HOOK=hook_old_binary_fails
    run_go_update real NEW-CRASH || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_file_content "$BACKEND_BIN" OLD "old binary is back in backend/"
    assert_output_has "$OUT" "lacylights did not come up after the rollback" "the stopped backend is reported"
}

# The files are back but the backend is down: a warning, not a success line.
test_go_rollback_backend_down_is_not_a_success() {
    new_case "test_go_rollback_backend_down_is_not_a_success"
    GO_UPDATE_HOOK=hook_old_binary_fails
    run_go_update real NEW-CRASH || return 0
    assert_output_has "$OUT" "files are restored from backup, but the backend did not come up" "the result is a warning"
    assert_output_lacks "$OUT" "lacylights-go restored from backup" "no success line"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_failing_mv_and_old_binary_fails() {
    hook_stale_prev_and_failing_mv
    OLD_START=fail
}

# All files were restored, so the DB stash is deleted even though the backend is
# down (run_go_update checks that no temp dir is left).
test_go_rollback_backend_down_keeps_return_code() {
    new_case "test_go_rollback_backend_down_keeps_return_code"
    GO_UPDATE_HOOK=hook_failing_mv_and_old_binary_fails
    run_go_update real NEW-OK || return 0
    assert_eq 1 "$RC" "update_repo returns 1"
    assert_output_has "$OUT" "lacylights did not come up after the rollback" "the stopped backend is reported"
    assert_output_lacks "$OUT" "also failed" "the file rollback counts as done"
}

# check_backend_port <expected> <.env content as a printf format, or "-" for no file>
check_backend_port() {
    local expected="$1" content="$2" port
    rm -f "$CASE_DIR/backend/.env"
    # shellcheck disable=SC2059 # the format holds the escapes
    [ "$content" = "-" ] || printf "$content" > "$CASE_DIR/backend/.env"
    # As in the real script, set -e is on inside: a missing file must not end it.
    # (After "$(...) ||" bash would ignore set -e, so switch it off out here.)
    set +e
    port=$(
        set -e
        # shellcheck disable=SC2030,SC2034
        LACYLIGHTS_ROOT="$CASE_DIR"
        get_backend_port 2>/dev/null
    )
    set -e
    assert_eq "$expected" "$port" "port for .env '$content'"
}

# shellcheck disable=SC2317,SC2329 # run through GO_UPDATE_HOOK
hook_custom_port() {
    echo "PORT=4100" > "$ROOT/backend/.env"
}

test_backend_health_uses_port_from_env() {
    new_case "test_backend_health_uses_port_from_env"
    mkdir -p "$CASE_DIR/backend"
    check_backend_port 4000 "-"
    check_backend_port 4000 'LOG_LEVEL=info\n'
    check_backend_port 4100 'PORT=4100\n'
    check_backend_port 4100 'PORT="4100"\r\n'
    check_backend_port 4100 "export PORT='4100' # note\n"
    check_backend_port 4100 'PORT=1\nPORT=4100\n'
    check_backend_port 4000 '#PORT=4100\n'
    check_backend_port 4000 'PORT=abc\n'
    check_backend_port 4000 'MY_PORT=4100\n'
    check_backend_port 4100 '  PORT = 4100 '
    check_backend_port 4000 'PORT=\n'
    check_backend_port 4000 'PORT=41 00\n'

    new_case "test_backend_health_uses_port_from_env_update"
    GO_UPDATE_HOOK=hook_custom_port
    run_go_update real NEW-OK || return 0
    assert_eq 0 "$RC" "update_repo returns 0"
    assert_events_in_order "health is asked on the configured port" \
        "health http://127.0.0.1:4100/health"
}

rc=0
test_roundtrip_preserves_all_db_files_and_backups
test_roundtrip_keeps_modes_and_mtimes
test_roundtrip_keeps_db_file_modes_and_mtimes
test_absent_items_are_skipped_and_not_created
test_nothing_present_is_a_noop
test_restore_replaces_existing_backups_without_nesting
test_preserve_fails_when_stash_unusable
test_preserve_fails_when_db_file_copy_fails
test_preserve_skips_file_that_vanishes_during_copy
test_preserve_drops_partial_copy_of_vanished_file
test_preserve_fails_when_partial_copy_cannot_be_removed
test_restore_fails_when_target_unusable
test_preserve_fails_when_only_backups_copy_fails
test_preserve_fails_when_only_present_db_file_copy_fails
test_restore_fails_when_only_db_file_copy_fails
test_restore_fails_when_only_backups_rm_fails
test_restore_fails_when_only_backups_copy_fails
test_symlinked_repo_dir_is_followed
test_sourcing_skips_main_and_executing_runs_it
test_go_rollback_restores_old_binary_real_dir
test_go_rollback_restores_old_binary_symlink
test_go_update_success_keeps_prev
test_go_update_flushes_prev_before_copy
test_go_update_continues_when_flush_fails
test_go_rollback_ignores_stale_prev
test_go_update_replaces_stale_prev
test_go_rollback_survives_bad_tarball
test_go_rollback_survives_missing_tarball
test_failed_rollback_says_stop_first
test_go_rollback_warns_when_stop_fails
test_go_rollback_after_partial_binary_copy
test_go_update_aborts_when_stash_fails
test_go_update_aborts_when_old_prev_cannot_be_removed
test_go_rollback_reports_failed_binary_restore
test_failed_binary_restore_prints_full_fix
test_go_rollback_without_old_binary
test_fe_rollback_unchanged
test_go_rollback_on_late_crash
test_go_rollback_on_restart_loop
test_go_rollback_on_flapping_unit
test_go_update_accepts_slow_but_stable_backend
test_go_update_keeps_backend_after_early_restart
test_go_rollback_on_late_restart
test_go_rollback_on_slow_restart_loop
test_go_rollback_without_process_id
test_go_update_healthy_backend_is_ready_at_once
test_go_update_accepts_backend_that_recovers
test_go_rollback_reports_backend_still_down
test_go_rollback_backend_down_is_not_a_success
test_go_rollback_backend_down_keeps_return_code
test_backend_health_uses_port_from_env

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)" >&2; exit 1; }
echo "all tests passed"

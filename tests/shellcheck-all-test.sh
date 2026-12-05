#!/usr/bin/env bash
#
# Tests for tests/shellcheck-all.sh, the runner that ShellChecks every shell
# script in the repo at error level.
#
# Each case builds a small throwaway git repo under one temp dir, stages a few
# fixture files (no commit is made, so no git identity is needed) and runs the
# runner against it. The cases check which files are picked (.sh names and
# sh/bash shebangs, tracked files only), that error-level findings fail, that
# warning-only findings pass, that paths with spaces work, and that the runner
# exits 2 instead of passing when ShellCheck is missing, when the folder is not
# a git checkout, or when it finds no shell files.
#
# Needs shellcheck and git on PATH. No network, no sudo.
#
# Usage: tests/shellcheck-all-test.sh

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="$TEST_DIR/shellcheck-all.sh"

# Keep git pointed at the fixture repos only, even when this test runs from a
# git hook (which sets these variables for the real repo).
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

FAILURES=0
# Resolve symlinks (macOS temp dirs live behind /var -> /private/var) so the
# ceiling below matches the paths git sees.
TMP_ROOT=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMP_ROOT"' EXIT

# Git must never treat a folder under TMP_ROOT as part of an outer repo, even
# if TMPDIR itself lives inside one.
export GIT_CEILING_DIRECTORIES="$TMP_ROOT"

pass() { echo "  ok   - $1"; }
fail() { echo "  FAIL - $1" >&2; FAILURES=$((FAILURES + 1)); }

# Fixture file contents.
CLEAN_BASH="#!/bin/bash
echo \"ok\"
"
# Error SC2145: "$@" mixed into a string.
SC2145_BASH="#!/bin/bash
echo \"args: \$@\"
"
# Warning SC2034 only (unused variable), no error-level finding.
WARN_ONLY="#!/bin/bash
unused=1
"
# Error SC2148 when the file is named .sh: no shebang.
NO_SHEBANG="echo hi
"

# make_repo <dir>: create <dir> and make it an empty git repo.
make_repo() {
    mkdir -p "$1"
    git -C "$1" init -q
}

# write_file <repo> <path> <content>: write <content> to <repo>/<path>.
write_file() {
    local repo="$1" path="$2" content="$3"
    mkdir -p "$(dirname "$repo/$path")"
    printf '%s' "$content" > "$repo/$path"
}

# track <repo> <path...>: stage files so git ls-files lists them.
track() {
    local repo="$1"
    shift
    git -C "$repo" add -f -- "$@"
}

# run_runner <args...>: run the runner with <args>.
# Sets: OUT_FILE (stdout and stderr together), STATUS (exit code).
run_runner() {
    OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
    STATUS=0
    "$RUNNER" "$@" >"$OUT_FILE" 2>&1 || STATUS=$?
}

# check <name> <expected exit code> [text that must appear in the output...]
check() {
    local name="$1" expected="$2" needle
    shift 2
    if [ "$STATUS" -ne "$expected" ]; then
        fail "$name (exit $STATUS, expected $expected; output: $(cat "$OUT_FILE"))"
        return
    fi
    for needle in "$@"; do
        if ! grep -qF -- "$needle" "$OUT_FILE"; then
            fail "$name (no '$needle' in output: $(cat "$OUT_FILE"))"
            return
        fi
    done
    pass "$name"
}

# --- Selection and a clean pass, on one mixed repo -------------------------

MIXED="$TMP_ROOT/mixed"
make_repo "$MIXED"
write_file "$MIXED" "a.sh" "$CLEAN_BASH"
write_file "$MIXED" "sub/b.sh" "$CLEAN_BASH"
write_file "$MIXED" "hooks/99-noext" "$CLEAN_BASH"
write_file "$MIXED" "tools/env-tool" "#!/usr/bin/env bash
echo \"ok\"
"
write_file "$MIXED" "tools/posix-tool" "#!/bin/sh
echo \"ok\"
"
write_file "$MIXED" "py-tool" "#!/usr/bin/env python3
print('ok')
"
write_file "$MIXED" "zsh-tool" "#!/bin/zsh
echo ok
"
write_file "$MIXED" "notes.txt" "hello
"
write_file "$MIXED" "untracked.sh" "$CLEAN_BASH"
track "$MIXED" a.sh sub/b.sh hooks/99-noext tools/env-tool tools/posix-tool \
    py-tool zsh-tool notes.txt

name="list selects .sh files and shell shebang files only"
run_runner --list "$MIXED"
expected_list="a.sh
hooks/99-noext
sub/b.sh
tools/env-tool
tools/posix-tool"
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "$expected_list" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

run_runner "$MIXED"
check "clean repo passes" 0 "checking 5 files"

# --- Error-level findings fail, warnings do not ------------------------------

repo="$TMP_ROOT/error-sh"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
write_file "$repo" "sub/b.sh" "$SC2145_BASH"
track "$repo" a.sh sub/b.sh
run_runner "$repo"
check "error in a .sh file fails" 1 "sub/b.sh" "SC2145"

repo="$TMP_ROOT/error-noext"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
write_file "$repo" "hooks/99-noext" "$SC2145_BASH"
track "$repo" a.sh hooks/99-noext
run_runner "$repo"
check "error in an extensionless shebang file fails" 1 "hooks/99-noext" "SC2145"

repo="$TMP_ROOT/warn-only"
make_repo "$repo"
write_file "$repo" "a.sh" "$WARN_ONLY"
track "$repo" a.sh
run_runner "$repo"
check "warning-only finding passes" 0

repo="$TMP_ROOT/no-shebang"
make_repo "$repo"
write_file "$repo" "x.sh" "$NO_SHEBANG"
track "$repo" x.sh
run_runner "$repo"
check ".sh file without shebang fails" 1 "SC2148"

repo="$TMP_ROOT/untracked"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
write_file "$repo" "bad.sh" "$SC2145_BASH"
track "$repo" a.sh
run_runner "$repo"
check "untracked files are ignored" 0

repo="$TMP_ROOT/spaces"
make_repo "$repo"
write_file "$repo" "dir with space/c.sh" "$SC2145_BASH"
track "$repo" "dir with space/c.sh"
run_runner "$repo"
check "paths with spaces are checked" 1 "dir with space/c.sh"

# --- Loud failures instead of a silent pass ----------------------------------

repo="$TMP_ROOT/no-shell"
make_repo "$repo"
write_file "$repo" "notes.txt" "hello
"
track "$repo" notes.txt
run_runner "$repo"
check "no shell files fails loudly" 2 "no shell files found"

repo="$TMP_ROOT/not-git"
mkdir -p "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
run_runner "$repo"
check "not a git checkout fails" 2 "not a git checkout"

repo="$TMP_ROOT/no-shellcheck"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
track "$repo" a.sh
mkdir -p "$TMP_ROOT/empty-bin"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
PATH="$TMP_ROOT/empty-bin" "$BASH" "$RUNNER" "$repo" >"$OUT_FILE" 2>&1 || STATUS=$?
check "shellcheck missing fails" 2 "shellcheck not found"

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)" >&2; exit 1; }
echo "all tests passed"

#!/usr/bin/env bash
#
# Tests for scripts/update-repos-wrapper.sh.
#
# Each case runs a copy of the wrapper next to a stub update-repos.sh that
# records the arguments it gets. Stub sudo and mkdir commands come first on
# PATH while the wrapper runs, so it never calls the real sudo and never
# creates /opt/lacylights/logs on the machine running the test.
#
# Checks that the "Running update script" log line shows the full argument
# list, and that every argument (including one with a space) reaches
# update-repos.sh unchanged.
#
# Usage: tests/update-repos-wrapper-test.sh

set -euo pipefail

# A CDPATH from the caller's shell would make the relative "cd" below jump to
# another folder.
unset CDPATH

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
WRAPPER="$REPO_ROOT/scripts/update-repos-wrapper.sh"

FAILURES=0
WORK_ROOT=$(mktemp -d)
trap 'rm -rf "$WORK_ROOT"' EXIT

pass() { echo "  ok   - $1"; }
fail() { echo "  FAIL - $1" >&2; FAILURES=$((FAILURES + 1)); }

# run_wrapper <args...>
# Sets up a fresh temp dir (TMP_ROOT) with a copy of the wrapper, a stub
# update-repos.sh and stub sudo/mkdir, then runs the wrapper with <args>.
# Sets: TMP_ROOT, EXPECTED_DIR, ARGS_FILE, STDERR_FILE, WRAPPER_STATUS.
run_wrapper() {
    TMP_ROOT=$(mktemp -d "$WORK_ROOT/run.XXXXXX")
    mkdir -p "$TMP_ROOT/scripts" "$TMP_ROOT/bin"
    cp "$WRAPPER" "$TMP_ROOT/scripts/update-repos-wrapper.sh"

    cat > "$TMP_ROOT/scripts/update-repos.sh" <<'EOF'
#!/usr/bin/env bash
{
    printf '%s\n' "$#"
    for arg in "$@"; do
        printf '%s\n' "$arg"
    done
} > "$ARGS_FILE"
exit 0
EOF
    # Both stubs fail. The wrapper treats a log folder it cannot create as a
    # warning and keeps going, so the update script still runs. If the wrapper
    # ever makes that failure fatal, these stubs must change too.
    printf '#!/bin/sh\nexit 1\n' > "$TMP_ROOT/bin/sudo"
    printf '#!/bin/sh\nexit 1\n' > "$TMP_ROOT/bin/mkdir"
    chmod +x "$TMP_ROOT/scripts/update-repos.sh" "$TMP_ROOT/bin/sudo" "$TMP_ROOT/bin/mkdir"

    EXPECTED_DIR=$(cd "$TMP_ROOT/scripts" && pwd)
    ARGS_FILE="$TMP_ROOT/args"
    STDERR_FILE="$TMP_ROOT/stderr"

    WRAPPER_STATUS=0
    ARGS_FILE="$ARGS_FILE" PATH="$TMP_ROOT/bin:$PATH" \
        bash "$TMP_ROOT/scripts/update-repos-wrapper.sh" "$@" \
        >/dev/null 2>"$STDERR_FILE" || WRAPPER_STATUS=$?
}

# check_log <name> <expected log text>
check_log() {
    local name="$1" expected="$2"
    if [ "$WRAPPER_STATUS" -ne 0 ]; then
        fail "$name (wrapper exited $WRAPPER_STATUS)"
    elif grep -qF -- "$expected" "$STDERR_FILE"; then
        pass "$name"
    else
        fail "$name (no line '$expected' in stderr: $(cat "$STDERR_FILE"))"
    fi
}

# check_args <name> <expected ARGS_FILE content>
check_args() {
    local name="$1" expected="$2" actual
    if [ ! -f "$ARGS_FILE" ]; then
        fail "$name (update-repos.sh was not run)"
        return
    fi
    actual=$(cat "$ARGS_FILE")
    if [ "$actual" = "$expected" ]; then
        pass "$name"
    else
        fail "$name (expected '$expected', got '$actual')"
    fi
}

run_wrapper update lacylights-go latest
check_log "full argument list is logged" \
    "Running update script: $EXPECTED_DIR/update-repos.sh update lacylights-go latest"
check_args "arguments reach update-repos.sh unchanged" \
    "$(printf '%s\n' 3 update lacylights-go latest)"

run_wrapper update "my repo"
if [ "$WRAPPER_STATUS" -ne 0 ]; then
    fail "arguments with spaces reach update-repos.sh unchanged (wrapper exited $WRAPPER_STATUS)"
elif [ ! -f "$ARGS_FILE" ] || [ "$(cat "$ARGS_FILE")" != "$(printf '%s\n' 2 update "my repo")" ]; then
    fail "arguments with spaces reach update-repos.sh unchanged (args file: $(cat "$ARGS_FILE" 2>/dev/null || echo missing))"
elif ! grep -qF -- "Running update script: $EXPECTED_DIR/update-repos.sh update my repo" "$STDERR_FILE"; then
    fail "arguments with spaces reach update-repos.sh unchanged (log line missing; stderr: $(cat "$STDERR_FILE"))"
else
    pass "arguments with spaces reach update-repos.sh unchanged"
fi

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)" >&2; exit 1; }
echo "all tests passed"

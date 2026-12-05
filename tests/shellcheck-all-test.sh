#!/usr/bin/env bash
#
# Tests for tests/shellcheck-all.sh, the runner that ShellChecks every shell
# script in the repo at error level.
#
# Each case builds a small throwaway git repo under one temp dir, stages a few
# fixture files (no commit is made, so no git identity is needed) and runs the
# runner against it. The cases check which files are picked (.sh names and
# sh/bash/dash/ksh shebangs, including env options and "busybox sh", but not a
# shell name that is only an argument or the value of an env NAME=value
# setting; tracked files only, never symlinks;
# a file in a merge conflict only once), that error-level findings fail, that
# warning-only findings pass, that paths with spaces work, and that "--" (in
# --list and in a real check), a set GIT_DIR and a set CDPATH are handled.
# They also check that the runner exits 2 instead of passing when ShellCheck
# or git is missing, when the folder is not a git checkout (showing git's own
# reason), when git cannot list the files, when it finds no shell files, or
# when it gets bad arguments, cannot make its temp file or cannot read a
# file without a .sh name. A ROOT named just "-" is checked in that folder, a
# relative TMPDIR leaves no temp file behind, a tracked file deleted from the
# work tree is skipped, and --list works without ShellCheck.
#
# Every case starts the runner with the same bash that runs this file ($BASH),
# so on a Mac "/bin/bash tests/shellcheck-all-test.sh" also checks that the
# runner works with bash 3.2.
#
# Needs shellcheck and git on PATH. No network, no sudo.
#
# Usage: tests/shellcheck-all-test.sh   (or: /bin/bash tests/shellcheck-all-test.sh)

set -euo pipefail

# A CDPATH from the caller's shell would make the relative "cd" below jump to
# another folder.
unset CDPATH

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="$TEST_DIR/shellcheck-all.sh"

# Keep git pointed at the fixture repos only, even when this test runs from a
# git hook (which sets these variables for the real repo).
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

FAILURES=0
# Resolve symlinks (macOS temp dirs live behind /var -> /private/var) so the
# ceiling below matches the paths git sees.
# mktemp runs on its own line so that, if it fails, set -e stops the script
# here. (Inside "$(cd "$(mktemp -d)" && pwd -P)" a failed mktemp would leave
# TMP_ROOT set to the current folder on older bash, and the trap would then
# delete it.)
TMP_ROOT=$(mktemp -d)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
trap 'rm -rf "$TMP_ROOT"' EXIT

# The fixture repos have no .shellcheckrc, so ShellCheck would fall back to
# the user's own ~/.shellcheckrc (or $XDG_CONFIG_HOME/shellcheckrc). A
# personal rc that turns off a check these cases need would make them fail,
# so point HOME and XDG_CONFIG_HOME at an empty folder. ShellCheck also reads
# extra options from SHELLCHECK_OPTS (for example "-e SC2145"), so clear it.
mkdir "$TMP_ROOT/home"
export HOME="$TMP_ROOT/home"
export XDG_CONFIG_HOME="$TMP_ROOT/home/.config"
unset SHELLCHECK_OPTS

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

# run_runner <args...>: run the runner with <args>, under this file's bash.
# Sets: OUT_FILE (stdout and stderr together), STATUS (exit code).
run_runner() {
    OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
    STATUS=0
    "$BASH" "$RUNNER" "$@" >"$OUT_FILE" 2>&1 || STATUS=$?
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

repo="$TMP_ROOT/env-s"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
write_file "$repo" "hooks/env-s-noext" "#!/usr/bin/env -S bash -e
echo \"args: \$@\"
"
track "$repo" a.sh hooks/env-s-noext
run_runner "$repo"
check "error in an env -S shebang file fails" 1 "hooks/env-s-noext" "SC2145"

repo="$TMP_ROOT/other-shells"
make_repo "$repo"
write_file "$repo" "tools/dash-tool" "#!/bin/dash
echo \"ok\"
"
write_file "$repo" "tools/ksh-tool" "#!/usr/bin/env ksh
echo \"ok\"
"
write_file "$repo" "tools/csh-tool" "#!/bin/csh
echo ok
"
track "$repo" tools/dash-tool tools/ksh-tool tools/csh-tool
name="list selects dash and ksh shebang files"
run_runner --list "$repo"
expected_list="tools/dash-tool
tools/ksh-tool"
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "$expected_list" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

# A tracked symlink is skipped, even when it points at a file with an error.
repo="$TMP_ROOT/symlink"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
write_file "$repo" "bad-target" "$SC2145_BASH"
ln -s bad-target "$repo/link.sh"
track "$repo" a.sh link.sh
run_runner "$repo"
check "tracked symlinks are skipped" 0 "checking 1 files"

# With no ROOT, the runner checks the repo that holds it (the folder above
# tests/), which is how CI and the pre-push step call it. Run it from another
# folder so the current folder cannot hide a wrong default.
repo="$TMP_ROOT/default-root"
make_repo "$repo"
write_file "$repo" "top.sh" "$CLEAN_BASH"
write_file "$repo" "scripts/b.sh" "$CLEAN_BASH"
mkdir -p "$repo/tests"
cp "$RUNNER" "$repo/tests/shellcheck-all.sh"
track "$repo" top.sh scripts/b.sh tests/shellcheck-all.sh
name="no ROOT checks the repo that holds the runner"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
(cd "$TMP_ROOT" && "$BASH" "$repo/tests/shellcheck-all.sh" --list) >"$OUT_FILE" 2>&1 || STATUS=$?
expected_list="scripts/b.sh
tests/shellcheck-all.sh
top.sh"
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "$expected_list" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

# A CDPATH set in the caller's shell must not move the default ROOT. Run the
# runner by a relative path (as "tests/shellcheck-all.sh" is run before a
# push) with CDPATH pointing at a decoy folder that also has a tests/ folder.
mkdir -p "$TMP_ROOT/cdpath-decoy/tests"
name="a set CDPATH does not change the default ROOT"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
(cd "$repo" && CDPATH="$TMP_ROOT/cdpath-decoy" "$BASH" tests/shellcheck-all.sh --list) >"$OUT_FILE" 2>&1 || STATUS=$?
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "$expected_list" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

# Shebangs where env gets options that take a value, or NAME=value settings,
# and busybox sh, are picked. A shell name that is only an argument to some
# other program is not.
repo="$TMP_ROOT/shebang-forms"
make_repo "$repo"
write_file "$repo" "tools/busybox-tool" "#!/bin/busybox sh
echo ok
"
write_file "$repo" "tools/env-u-tool" "#!/usr/bin/env -u NAME bash
echo ok
"
write_file "$repo" "tools/env-var-tool" "#!/usr/bin/env -S LANG=C bash -e
echo ok
"
write_file "$repo" "tools/py-arg-tool" "#!/usr/bin/python3 /opt/tool/sh
print('ok')
"
write_file "$repo" "tools/env-py-arg-tool" "#!/usr/bin/env python3 sh
print('ok')
"
write_file "$repo" "tools/env-u-py-tool" "#!/usr/bin/env -u bash python3
print('ok')
"
track "$repo" tools/busybox-tool tools/env-u-tool tools/env-var-tool \
    tools/py-arg-tool tools/env-py-arg-tool tools/env-u-py-tool
name="list picks env-option and busybox shebangs, not shell names used as arguments"
run_runner --list "$repo"
expected_list="tools/busybox-tool
tools/env-u-tool
tools/env-var-tool"
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "$expected_list" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

# A NAME=value setting whose value is a shell path is not the shell env runs.
# The program after it decides: python3 is not picked, bash is.
repo="$TMP_ROOT/env-settings"
make_repo "$repo"
write_file "$repo" "tools/env-setting-bash" "#!/usr/bin/env -S SHELL=/bin/sh bash
echo ok
"
write_file "$repo" "tools/env-shell-var-py" "#!/usr/bin/env -S SHELL=/bin/bash python3
print('ok')
"
write_file "$repo" "tools/env-path-var-py" "#!/usr/bin/env PATH=/x/sh python3
print('ok')
"
track "$repo" tools/env-setting-bash tools/env-shell-var-py tools/env-path-var-py
name="a shell path inside an env NAME=value setting does not count"
run_runner --list "$repo"
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "tools/env-setting-bash" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

# "--" ends the options, so a ROOT whose name starts with "-" works.
repo="$TMP_ROOT/-dash-root"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
track "$repo" a.sh
name="-- lets ROOT start with a dash"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
(cd "$TMP_ROOT" && "$BASH" "$RUNNER" --list -- -dash-root) >"$OUT_FILE" 2>&1 || STATUS=$?
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "a.sh" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

# The same ROOT in a real check (no --list): the runner must still cd into it.
name="-- lets a real check run in a ROOT that starts with a dash"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
(cd "$TMP_ROOT" && "$BASH" "$RUNNER" -- -dash-root) >"$OUT_FILE" 2>&1 || STATUS=$?
check "$name" 0 "checking 1 files"

# A ROOT named just "-" must be checked in that folder. cd reads a lone "-"
# as $OLDPWD, so OLDPWD points at a decoy folder whose a.sh has an error.
# If the runner listed "./-" but checked the decoy, it would exit 1.
mkdir -p "$TMP_ROOT/lone-dash"
repo="$TMP_ROOT/lone-dash/-"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
track "$repo" a.sh
write_file "$TMP_ROOT/lone-dash-decoy" "a.sh" "$SC2145_BASH"
name="a ROOT named - is checked in that folder, not in \$OLDPWD"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
(cd "$TMP_ROOT/lone-dash-decoy" && cd "$TMP_ROOT/lone-dash" && "$BASH" "$RUNNER" -- -) \
    >"$OUT_FILE" 2>&1 || STATUS=$?
check "$name" 0 "checking 1 files"

# A GIT_DIR left over from a git hook must not make the runner list another
# repo's files instead of ROOT's.
repo="$TMP_ROOT/git-dir-set"
make_repo "$repo"
write_file "$repo" "only.sh" "$CLEAN_BASH"
track "$repo" only.sh
name="a set GIT_DIR does not change which repo is listed"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
GIT_DIR="$MIXED/.git" "$BASH" "$RUNNER" --list "$repo" >"$OUT_FILE" 2>&1 || STATUS=$?
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "only.sh" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi

# A file in a merge conflict sits in the index once per stage (1, 2 and 3).
# The runner must list and check it once. The stages are written straight
# into the index, so no commit or git identity is needed.
repo="$TMP_ROOT/conflict"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
blob=$(git -C "$repo" hash-object -w a.sh)
printf '100644 %s 1\ta.sh\n100644 %s 2\ta.sh\n100644 %s 3\ta.sh\n' \
    "$blob" "$blob" "$blob" | git -C "$repo" update-index --index-info
name="a file in a merge conflict is listed once"
run_runner --list "$repo"
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "a.sh" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi
run_runner "$repo"
check "a file in a merge conflict is checked once" 0 "checking 1 files"

# A file git still tracks but that was deleted from the work tree (not yet
# staged as deleted) is skipped, so ShellCheck is never handed a missing path.
repo="$TMP_ROOT/deleted"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
write_file "$repo" "gone.sh" "$CLEAN_BASH"
track "$repo" a.sh gone.sh
rm "$repo/gone.sh"
name="a tracked file deleted from the work tree is skipped"
run_runner --list "$repo"
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ "$(cat "$OUT_FILE")" != "a.sh" ]; then
    fail "$name (got: $(cat "$OUT_FILE"))"
else
    pass "$name"
fi
run_runner "$repo"
check "a tracked file deleted from the work tree is not checked" 0 "checking 1 files"

# --list only picks files, so it must work without ShellCheck. PATH holds
# only the commands the runner needs for that: git, mktemp and rm.
mkdir -p "$TMP_ROOT/list-only-bin"
for cmd in git mktemp rm; do
    ln -s "$(command -v "$cmd")" "$TMP_ROOT/list-only-bin/$cmd"
done
name="--list works without ShellCheck on PATH"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
PATH="$TMP_ROOT/list-only-bin" "$BASH" "$RUNNER" --list "$MIXED" >"$OUT_FILE" 2>&1 || STATUS=$?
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

# --- Loud failures instead of a silent pass ----------------------------------

# A tracked file without a .sh name that cannot be read might be a shell
# script, so the runner must stop instead of skipping it. Root can read any
# file, so this case is skipped when run as root.
repo="$TMP_ROOT/unreadable"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
write_file "$repo" "hook" "$SC2145_BASH"
track "$repo" a.sh hook
chmod 000 "$repo/hook"
if [ -r "$repo/hook" ]; then
    pass "an unreadable file without a .sh name fails loudly (skipped: running as root)"
else
    run_runner "$repo"
    check "an unreadable file without a .sh name fails loudly" 2 "cannot read hook"
fi
chmod 644 "$repo/hook"

run_runner --bogus "$MIXED"
check "unknown option fails" 2 "unknown option: --bogus"

run_runner "$MIXED" "$MIXED"
check "more than one ROOT fails" 2 "too many arguments"

# Run from inside a git repo: there "git -C ''" lists that repo, so only the
# empty-ROOT check stops the run with this message.
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
(cd "$MIXED" && "$BASH" "$RUNNER" --list "") >"$OUT_FILE" 2>&1 || STATUS=$?
check "an empty ROOT fails" 2 "ROOT is empty"

# If the runner cannot make its temp file (here TMPDIR is a folder that does
# not exist), it must stop with its own message and exit 2.
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
TMPDIR="$TMP_ROOT/no-such-tmp" "$BASH" "$RUNNER" "$MIXED" >"$OUT_FILE" 2>&1 || STATUS=$?
check "a temp file that cannot be made fails loudly" 2 "could not create a temp file"

# A stub git that runs the real git (REAL_GIT) for every command except
# "ls-files", which fails.
REAL_GIT=$(command -v git)
mkdir -p "$TMP_ROOT/failing-git-bin"
cat > "$TMP_ROOT/failing-git-bin/git" <<'EOF'
#!/bin/sh
for arg in "$@"; do
    [ "$arg" = ls-files ] && exit 1
done
exec "$REAL_GIT" "$@"
EOF
chmod +x "$TMP_ROOT/failing-git-bin/git"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
REAL_GIT="$REAL_GIT" PATH="$TMP_ROOT/failing-git-bin:$PATH" \
    "$BASH" "$RUNNER" "$MIXED" >"$OUT_FILE" 2>&1 || STATUS=$?
check "git ls-files failure fails loudly" 2 "git ls-files failed"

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

# Git's own reason is shown, not hidden. LC_ALL=C keeps git's message in
# English.
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
LC_ALL=C "$BASH" "$RUNNER" "$repo" >"$OUT_FILE" 2>&1 || STATUS=$?
check "not a git checkout shows git's own reason" 2 "not a git repository" \
    "shellcheck-all: not a git checkout"

# With a relative TMPDIR, the runner's temp list file is made relative to the
# starting folder, and the check later moves into ROOT. The file must still be
# deleted.
repo="$TMP_ROOT/relative-tmpdir"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
track "$repo" a.sh
mkdir -p "$TMP_ROOT/start/tmp"
name="a relative TMPDIR leaves no temp file behind"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
(cd "$TMP_ROOT/start" && TMPDIR=tmp "$BASH" "$RUNNER" "$repo") >"$OUT_FILE" 2>&1 || STATUS=$?
left=$(ls -A "$TMP_ROOT/start/tmp")
if [ "$STATUS" -ne 0 ]; then
    fail "$name (exit $STATUS, expected 0; output: $(cat "$OUT_FILE"))"
elif [ -n "$left" ]; then
    fail "$name (left behind: $left)"
else
    pass "$name"
fi

# With ShellCheck on PATH but no git, the runner must say git is missing.
repo="$TMP_ROOT/no-git"
make_repo "$repo"
write_file "$repo" "a.sh" "$CLEAN_BASH"
track "$repo" a.sh
mkdir -p "$TMP_ROOT/shellcheck-only-bin"
ln -s "$(command -v shellcheck)" "$TMP_ROOT/shellcheck-only-bin/shellcheck"
OUT_FILE=$(mktemp "$TMP_ROOT/out.XXXXXX")
STATUS=0
PATH="$TMP_ROOT/shellcheck-only-bin" "$BASH" "$RUNNER" "$repo" >"$OUT_FILE" 2>&1 || STATUS=$?
check "git missing fails loudly" 2 "git not found"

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

#!/usr/bin/env bash
#
# Run ShellCheck at error level over every shell script in the repo.
#
# A file is checked when git tracks it, it is a regular file (not a symlink),
# and either its name ends in .sh or its first line is a sh, bash, dash or ksh
# shebang (for example "#!/bin/bash", "#!/bin/sh", "#!/usr/bin/env bash" or
# "#!/usr/bin/env -S bash -e").
# Picking files by shebang means a new script in a new folder, or one with no
# .sh name (like the NetworkManager dispatcher script), is checked without
# anyone editing CI. Untracked files are never checked.
#
# The runner fails loudly instead of passing by checking nothing: it exits 2
# when ShellCheck is missing, when ROOT is not a git checkout, when git cannot
# list the files, or when no shell files are found. It works with bash 3.2
# (macOS /bin/bash) and newer.
#
# Usage: tests/shellcheck-all.sh [--list] [ROOT]
#   --list  print the chosen files (paths relative to ROOT), one per line
#   ROOT    folder to check (default: the repo that holds this script)
#
# Exit codes: 0 = no error-level findings (or --list worked),
#             1 = ShellCheck found errors (ShellCheck's own exit code),
#             2 = usage error, ShellCheck missing, not a git checkout,
#                 git ls-files failed, or no shell files found.
# Once ShellCheck runs, the runner exits with ShellCheck's own code, so 2 to 4
# can also come from ShellCheck itself (for example 2 when it cannot read a
# file). The runner's own errors print a "shellcheck-all:" message;
# ShellCheck's do not. Any code other than 0 is a failure either way.

set -euo pipefail

die() {
    echo "shellcheck-all: $1" >&2
    exit 2
}

# Parse arguments with bash builtins only.
LIST_ONLY=false
ROOT=""
ROOT_GIVEN=false
for arg in "$@"; do
    case "$arg" in
        --list)
            LIST_ONLY=true
            ;;
        -*)
            die "unknown option: $arg (usage: shellcheck-all.sh [--list] [ROOT])"
            ;;
        *)
            if [ "$ROOT_GIVEN" = true ]; then
                die "too many arguments (usage: shellcheck-all.sh [--list] [ROOT])"
            fi
            ROOT="$arg"
            ROOT_GIVEN=true
            ;;
    esac
done

# Check for ShellCheck before running any other external command, so a
# missing ShellCheck is reported clearly even when PATH is empty.
if [ "$LIST_ONLY" = false ] && ! command -v shellcheck >/dev/null 2>&1; then
    die "shellcheck not found on PATH"
fi

if [ "$ROOT_GIVEN" = false ]; then
    ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

# rev-parse prints "false" (with exit 0) inside a .git directory, so require
# both success and the text "true".
inside_work_tree=$(git -C "$ROOT" rev-parse --is-inside-work-tree 2>/dev/null || true)
if [ "$inside_work_tree" != "true" ]; then
    die "not a git checkout: $ROOT"
fi

# The shell name must come right after a "/" or after "env" plus any env
# options (such as "-S"), so "#!/usr/bin/env -S bash -e" counts too.
SHELL_SHEBANG='^#!.*(/|env[[:space:]]+(-[^[:space:]]*[[:space:]]+)*)(ba|da|k)?sh([[:space:]]|$)'

# Save the git file list to a temp file first, so a failing git is caught
# right here. (Reading from "< <(git ...)" and then checking 'wait "$!"'
# needs bash 4.4 or newer, and macOS /bin/bash is 3.2.)
LIST_FILE=$(mktemp "${TMPDIR:-/tmp}/shellcheck-all.XXXXXX") || die "could not create a temp file"
trap 'rm -f "$LIST_FILE"' EXIT
git -C "$ROOT" ls-files -z > "$LIST_FILE" || die "git ls-files failed in $ROOT"

FILES=()
while IFS= read -r -d '' path; do
    full="$ROOT/$path"
    if [ ! -f "$full" ] || [ -L "$full" ]; then
        continue
    fi
    if [[ $path == *.sh ]]; then
        FILES+=("$path")
        continue
    fi
    first_line=""
    IFS= read -r first_line < "$full" || true
    if [[ $first_line =~ $SHELL_SHEBANG ]]; then
        FILES+=("$path")
    fi
done < "$LIST_FILE"

if [ "${#FILES[@]}" -eq 0 ]; then
    die "no shell files found under $ROOT"
fi

if [ "$LIST_ONLY" = true ]; then
    printf '%s\n' "${FILES[@]}"
    exit 0
fi

version=""
while IFS= read -r line; do
    case "$line" in
        "version: "*) version="${line#version: }" ;;
    esac
done < <(shellcheck --version)

echo "shellcheck-all: checking ${#FILES[@]} files with ShellCheck $version at -S error"
cd "$ROOT"
status=0
shellcheck -S error -- "${FILES[@]}" || status=$?
exit "$status"

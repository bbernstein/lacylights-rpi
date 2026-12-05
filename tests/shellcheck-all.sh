#!/usr/bin/env bash
#
# Run ShellCheck at error level over every shell script in the repo.
#
# A file is checked when git tracks it, it is a regular file (not a symlink),
# and either its name ends in .sh or its first line is a sh or bash shebang
# (for example "#!/bin/bash", "#!/bin/sh" or "#!/usr/bin/env bash").
# Picking files by shebang means a new script in a new folder, or one with no
# .sh name (like the NetworkManager dispatcher script), is checked without
# anyone editing CI. Untracked files are never checked.
#
# The runner fails loudly instead of passing by checking nothing: it exits 2
# when ShellCheck is missing, when ROOT is not a git checkout, or when no shell
# files are found.
#
# Usage: tests/shellcheck-all.sh [--list] [ROOT]
#   --list  print the chosen files (paths relative to ROOT), one per line
#   ROOT    folder to check (default: the repo that holds this script)
#
# Exit codes: 0 = no error-level findings (or --list worked),
#             1 = ShellCheck found errors (ShellCheck's own exit code),
#             2 = usage error, ShellCheck missing, not a git checkout,
#                 or no shell files found.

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

SHELL_SHEBANG='^#!.*(/|env[[:space:]]+)(ba)?sh([[:space:]]|$)'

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
done < <(git -C "$ROOT" ls-files -z)
if ! wait "$!"; then
    die "git ls-files failed in $ROOT"
fi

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

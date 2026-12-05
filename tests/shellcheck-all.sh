#!/usr/bin/env bash
#
# Run ShellCheck at error level over every shell script in the repo.
#
# A file is checked when git tracks it, it is a regular file (not a symlink),
# and either its name ends in .sh or its first line is a sh, bash, dash or ksh
# shebang (for example "#!/bin/bash", "#!/bin/sh", "#!/usr/bin/env bash",
# "#!/usr/bin/env -S bash -e" or "#!/bin/busybox sh"). The notes above
# SHELL_NAME list the shebangs that are not picked.
# Picking files by shebang means a new script in a new folder, or one with no
# .sh name (like the NetworkManager dispatcher script), is checked without
# anyone editing CI. Untracked files are never checked.
#
# The runner fails loudly instead of passing by checking nothing: it exits 2
# when ShellCheck or git is missing, when ROOT is not a git checkout, when it
# cannot make its temp file, when git cannot list the files, when a tracked
# file without a .sh name cannot be read (so its shebang cannot be checked),
# or when no shell files are found. It works with bash 3.2 (macOS /bin/bash)
# and newer.
#
# Usage: tests/shellcheck-all.sh [--list] [--] [ROOT]
#   --list  print the chosen files (paths relative to ROOT), one per line
#   --      end of options (use it when ROOT starts with "-")
#   ROOT    folder to check (default: the repo that holds this script)
#
# Exit codes: 0 = no error-level findings (or --list worked),
#             1 = ShellCheck found errors (ShellCheck's own exit code),
#             2 = usage error, ShellCheck or git missing, not a git
#                 checkout, temp file could not be made, git ls-files
#                 failed, a file without a .sh name could not be read, or
#                 no shell files found.
# Once ShellCheck runs, the runner exits with ShellCheck's own code, so 2 to 4
# can also come from ShellCheck itself (for example 2 when it cannot read a
# file). The runner's own errors print a "shellcheck-all:" message;
# ShellCheck's do not. Any code other than 0 is a failure either way.

set -euo pipefail

# A CDPATH from the caller's shell would make the relative "cd" below jump to
# another folder (and print its name), so the default ROOT would be wrong.
unset CDPATH

die() {
    echo "shellcheck-all: $1" >&2
    exit 2
}

# Parse arguments with bash builtins only.
LIST_ONLY=false
ROOT=""
ROOT_GIVEN=false
OPTIONS_DONE=false
for arg in "$@"; do
    # "--" ends the options, so a ROOT that starts with "-" can follow it.
    if [ "$OPTIONS_DONE" = false ]; then
        case "$arg" in
            --)
                OPTIONS_DONE=true
                continue
                ;;
            --list)
                LIST_ONLY=true
                continue
                ;;
            -*)
                die "unknown option: $arg (usage: shellcheck-all.sh [--list] [--] [ROOT])"
                ;;
        esac
    fi
    if [ "$ROOT_GIVEN" = true ]; then
        die "too many arguments (usage: shellcheck-all.sh [--list] [--] [ROOT])"
    fi
    ROOT="$arg"
    ROOT_GIVEN=true
done

# An empty ROOT (for example from an unset variable) would make "git -C"
# list the current folder while every path is joined as "/path", so stop.
if [ "$ROOT_GIVEN" = true ] && [ -z "$ROOT" ]; then
    die "ROOT is empty (usage: shellcheck-all.sh [--list] [--] [ROOT])"
fi

# Even after "--", cd reads a lone "-" as "go back to $OLDPWD", while
# "git -C -" uses the folder named "-". Write that ROOT as "./-" so git and
# cd use the same folder.
if [ "$ROOT_GIVEN" = true ] && [ "$ROOT" = "-" ]; then
    ROOT="./-"
fi

# Check for ShellCheck before running any other external command, so a
# missing ShellCheck is reported clearly even when PATH is empty.
if [ "$LIST_ONLY" = false ] && ! command -v shellcheck >/dev/null 2>&1; then
    die "shellcheck not found on PATH"
fi
if ! command -v git >/dev/null 2>&1; then
    die "git not found on PATH"
fi

if [ "$ROOT_GIVEN" = false ]; then
    ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

# Make "git -C ROOT" look at ROOT only. A git hook sets these variables for
# the repo that runs it, and git would then list that repo's files instead.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

# rev-parse prints "false" (with exit 0) inside a .git directory, so require
# both success and the text "true". Git's own error (for example "not a git
# repository" or "dubious ownership") is left on stderr, so the real reason
# shows above the runner's message.
inside_work_tree=$(git -C "$ROOT" rev-parse --is-inside-work-tree || true)
if [ "$inside_work_tree" != "true" ]; then
    die "not a git checkout: $ROOT"
fi

# Pick a file by its shebang only when the program it runs is a shell:
#  - the program itself is sh, bash, dash or ksh ("#!/bin/bash -e"), or
#  - the program is env or busybox, and the shell comes after it. Before the
#    shell, env may get options ("-i", "-S", "-u NAME", "-C DIR", "-P PATH",
#    "--unset NAME", "--split-string" and a few others) and NAME=value
#    settings, as in "#!/usr/bin/env -S bash -e" or "#!/bin/busybox sh".
# Only the program and the words env reads count, so a shell name that is
# just an argument ("#!/usr/bin/python3 /opt/tool/sh") does not count. The
# shell's path may not hold "=", so a NAME=value setting whose value is a
# shell path ("#!/usr/bin/env -S SHELL=/bin/bash python3") is not read as
# the shell either.
# zsh and csh are left out on purpose: ShellCheck cannot check them.
# Other shells ShellCheck knows ("#!/bin/ash", "#!/usr/bin/env ksh93",
# "#!/usr/bin/env bats") are not picked by their shebang either; give such a
# script a .sh name so it is checked.
# Being picked does not mean ShellCheck 0.11.0 can pass the shebang. Without
# -S, Linux hands everything after env to env as one word, so a shebang like
# "#!/usr/bin/env -u NAME bash" does not run and ShellCheck reports SC2096.
# With -S, ShellCheck does not understand the options that take a value
# ("-S -u NAME bash", "-S -C DIR bash") and reports SC1008; add a
# "# shellcheck shell=bash" line under such a shebang.
# Rare env forms are not handled, and the pattern is not meant to grow to
# cover them: "-a NAME" / "--argv0" (NAME is read as the program), options
# glued to the shell ("-Sbash", "--split-string=bash"), short options grouped
# with one that takes a value ("-iu NAME"), and the signal options. Give a new
# script a .sh name or a plain shebang like "#!/usr/bin/env bash".
SHELL_NAME='([^[:space:]=]*/)?(ba|da|k)?sh'
ENV_ARG='[[:space:]]+((-[uCP]|--(unset|chdir))[[:space:]]+[^[:space:]]+|-[uCP][^[:space:]]+|-[^uCP[:space:]-][^[:space:]]*|--(ignore-environment|null|debug|split-string)?|[^[:space:]]*=[^[:space:]]*)'
SHELL_SHEBANG="^#![[:space:]]*([^[:space:]]*/)?((ba|da|k)?sh|(env($ENV_ARG)*|busybox)[[:space:]]+$SHELL_NAME)([[:space:]]|\$)"

# Save the git file list to a temp file first, so a failing git is caught
# right here. (Reading from "< <(git ...)" and then checking 'wait "$!"'
# needs bash 4.4 or newer, and macOS /bin/bash is 3.2.)
LIST_FILE=$(mktemp "${TMPDIR:-/tmp}/shellcheck-all.XXXXXX") || die "could not create a temp file"
trap 'rm -f "$LIST_FILE"' EXIT
git -C "$ROOT" ls-files -z > "$LIST_FILE" || die "git ls-files failed in $ROOT"

FILES=()
prev=""
while IFS= read -r -d '' path; do
    # During a merge conflict git lists a path once per stage (up to three
    # times, one after another). Check it only once.
    if [ "$path" = "$prev" ]; then
        continue
    fi
    prev=$path
    full="$ROOT/$path"
    if [ ! -f "$full" ] || [ -L "$full" ]; then
        continue
    fi
    if [[ $path == *.sh ]]; then
        FILES+=("$path")
        continue
    fi
    # A file that cannot be read might be a shell script, so stop instead of
    # skipping it. (A .sh file is handed to ShellCheck above, which reports
    # it.)
    if [ ! -r "$full" ]; then
        die "cannot read $path, so cannot tell if it is a shell script"
    fi
    first_line=""
    IFS= read -r first_line < "$full" || true
    if [[ $first_line =~ $SHELL_SHEBANG ]]; then
        FILES+=("$path")
    fi
done < "$LIST_FILE"

# The list has been read, so delete it now and drop the trap. The trap would
# otherwise run after the "cd" below, and with a relative TMPDIR it would look
# for the file in the wrong folder and leave it behind.
rm -f "$LIST_FILE"
trap - EXIT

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
# "--" so a ROOT that starts with "-" is not read as a cd option.
cd -- "$ROOT"
status=0
shellcheck -S error -- "${FILES[@]}" || status=$?
exit "$status"

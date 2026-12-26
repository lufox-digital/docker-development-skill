#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# The clean-up of a phantom bind directory runs inside the mounted project. The
# command of diagnosis-and-fix.md is taken from the file and run here on a
# scratch directory in place of the mount: it must remove an empty directory
# and leave everything else alone, also when the placeholder stays empty.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOC="$(cd "$HERE/.." && pwd)/skills/docker-via-wsl/references/diagnosis-and-fix.md"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$expected', got '$actual'"
        fail=1
    fi
}

# What follows the image name: the command the container runs.
command_line="$(sed -n 's/.*docker run .*:\/work alpine \(.*\)"$/\1/p' "$DOC")"
check "one clean-up command in the document" 1 "$(grep -c . <<< "$command_line")"

run() { # run <directory name> — the documented command on a fresh project
    local name="$1" project="$WORK/work"
    rm -rf "$project"
    mkdir -p "$project/config" "$project/phantom"
    echo data > "$project/config/init.sql"
    local cmd="${command_line//<phantom-dir>/$name}"
    read -ra words <<< "${cmd//\/work/$project}"
    # Only these two programs can be meant here.
    case "${words[0]:-}" in
        rm | rmdir) "${words[@]}" 2> /dev/null ;;
        *) echo "unknown command: $cmd" ;;
    esac
    (cd "$WORK" && find work -mindepth 1 | sort | paste -sd ' ' -)
}

check "an empty phantom directory is removed" \
    "work/config work/config/init.sql" "$(run phantom)"
check "a directory with files stays" \
    "work/config work/config/init.sql work/phantom" "$(run config)"
check "an empty name leaves the project alone" \
    "work/config work/config/init.sql work/phantom" "$(run '')"

if [[ "$fail" -eq 0 ]]; then echo "All phantom-dir tests passed"; fi
exit "$fail"

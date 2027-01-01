#!/bin/sh
# Prints how many counts of references the programs here have: the operations `retain` and
# `release` in their MIR, and the updates of counts when they run. With EXPECTED, which is
# expected.md, it fails if something else is there.
# measure.sh ZGO [EXPECTED]
set -eu
zgo=$1
here=$(dirname "$0")
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

{
    echo '| Program | `retain` | `release` | Objects | Retains | Releases |'
    echo '| --- | --- | --- | --- | --- | --- |'
    for file in "$here"/*.go; do
        "$zgo" dump mir "$file" >"$work/mir"
        "$zgo" build -rcdebug -o "$work/program" "$file"
        ZGODEBUG=rccounts=1 "$work/program" 2>&1 |
            awk -v name="$(basename "$file" .go)" -v retains="$(grep -c ' = retain' "$work/mir")" -v releases="$(grep -c '^ *release ' "$work/mir")" \
                '/^rcdebug: .* retains/ { printf "| `%s` | %d | %d | %d | %d | %d |\n", name, retains, releases, $2, $4, $6 }'
    done
} >"$work/table"
if [ $# -gt 1 ]; then diff -u "$2" "$work/table"; else cat "$work/table"; fi

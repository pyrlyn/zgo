#!/bin/sh
# Checks where `zgo build -m` says that the objects of test/run/objects.go are.
# test.sh ZGO
set -eu
here=$(dirname "$0")
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

"$1" build -m -o "$work/program" "$here/../run/objects.go" 2>"$work/output"
diff -u "$here/expected" "$work/output"

#!/bin/sh
# Prints how many nanoseconds the operations of main.go take with zgo and with stock Go: the
# best of five runs. ZGO has to be built with -Doptimize=ReleaseFast.
# measure.sh ZGO
set -eu
here=$(dirname "$0")
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
"$1" build -o "$work/zgo" "$here/main.go"
go build -o "$work/go" "$here/main.go"

echo '| Operation | Processors | zgo | Go |'
echo '| --- | --- | --- | --- |'
for processors in 1 8; do
    for compiler in zgo go; do
        for _ in 1 2 3 4 5; do
            GOMAXPROCS=$processors "$work/$compiler" 2>&1
        done | awk -v compiler=$compiler '{
            time = $NF; sub(/ [^ ]*$/, "")
            if (!($0 in best)) names[++n] = $0
            if (!($0 in best) || time < best[$0]) best[$0] = time
        } END { for (i = 1; i <= n; i++) print compiler "\t" names[i] "\t" best[names[i]] }'
    done | awk -F '\t' -v processors=$processors '
        $1 == "zgo" { zgo[$2] = $3 }
        $1 == "go" { print "| " $2 " | " processors " | " zgo[$2] " | " $3 " |" }'
done

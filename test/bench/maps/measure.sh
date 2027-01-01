#!/bin/sh
# Prints how many nanoseconds of processor time the operations of main.go take with zgo and
# with stock Go: the difference between many rounds and a few, the best of five runs.
# ZGO has to be built with -Doptimize=ReleaseFast.
# measure.sh ZGO
set -eu
zgo=$1
here=$(dirname "$0")
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
export GOMAXPROCS=1

seconds() {
    for _ in 1 2 3 4 5; do
        /usr/bin/time -p "$1" 2>&1 | awk '/^(user|sys)/ { s += $2 } END { print s }'
    done | sort -n | head -n 1
}

echo '| Workload | zgo | Go |'
echo '| --- | --- | --- |'
workload=0
while read -r millions name; do
    for times in 1 5; do
        file=$work/$times.go
        sed -e "s/^const workload = .*/const workload = $workload/" -e "s/^const rounds = .*/const rounds = $((times * millions))000000/" "$here/main.go" >"$file"
        "$zgo" build -o "$work/zgo$times" "$file"
        go build -o "$work/go$times" "$file"
    done
    printf '| %s' "$name"
    for compiler in zgo go; do
        echo "$(seconds "$work/${compiler}5") $(seconds "$work/${compiler}1") $millions"
    done | awk '{ printf " | %.1f", ($1 - $2) / (4 * $3) * 1000 }'
    echo ' |'
    workload=$((workload + 1))
done <<END
20 read, 8 entries
20 read, 1000 entries
10 read, 1000000 entries
20 read a missing key, 1000 entries
20 read with a string, 1000 entries
10 insert up to 1000 entries
4 insert up to 1000000 entries
20 insert up to 1000 entries, with a hint
20 \`m[k]++\`, 1000 entries
10 delete and insert, 1000 entries
10 replace an element with a new object, 1000 entries
50 loop over 8 entries
50 loop over 1000 entries
50 loop over 1000000 entries
END

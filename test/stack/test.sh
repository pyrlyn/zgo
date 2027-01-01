#!/bin/sh
# Checks the error of stock Go for a goroutine that needs more stack than it has, and the
# ways to give it more.
# test.sh ZGO
set -eu
here=$(dirname "$0")
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

fail() {
    echo "$1" >&2
    head -n 20 "$work/output" >&2
    exit 1
}

# Runs the command, which has to end with that error, and shows the functions in its trace.
overflow() {
    code=0
    "$@" >"$work/output" 2>&1 || code=$?
    [ $code = 2 ] || fail "$* ends with $code"
    # The functions, without where they are.
    sed -nE -e '2,5p' -e 's/^(main\.[a-z]*)\(\.\.\.\)$/\1/p' -e 's/^\.\.\.[0-9]+ (frames elided\.\.\.)$/\1/p' "$work/output" |
        sed -E 's/0x[0-9a-f]+/ADDRESS/g' >"$work/shown"
}

# Checks that the two functions take turns in the trace, and that main.main is its end.
expect() {
    {
        echo 'runtime: goroutine stack exceeds 8388608-byte limit'
        echo 'runtime: sp=ADDRESS stack=[ADDRESS, ADDRESS]'
        printf 'fatal error: stack overflow\n\n'
        awk -v first="$1" -v second="$2" 'BEGIN {
            for (i = 0; i < 50; i++) print i % 2 ? second : first
            print "frames elided..."
        }'
    } >"$work/expected"
    # Where the elided ones end depends on the sizes of the frames.
    head -n 55 "$work/shown" | diff "$work/expected" - >&2 || fail 'wrong start of the trace'
    [ "$(wc -l <"$work/shown")" -eq 105 ] && [ "$(tail -n 1 "$work/shown")" = main.main ] || fail 'wrong end of the trace'
}

for level in 0 2; do
    program=$work/program$level
    "$1" build "-O$level" -o "$program" "$here/main.go"
    [ "$("$program" 2>&1)" = '50000 7' ]
    overflow "$program" small
    expect main.deep main.deep
    overflow "$program" in turn
    if grep -q '^main.even' "$work/shown" && [ "$(sed -n 5p "$work/shown")" = main.odd ]; then
        expect main.odd main.even
    else
        expect main.even main.odd
    fi
    overflow "$program" larger than guard
    expect main.large main.large
done

program=$work/program0
enough=$(printf '50000 7\n1000000')
overflow "$program" a b c d
[ "$(ZGOSTACK=128MiB "$program" a b c d 2>&1)" = "$enough" ]
"$1" build -O0 -stack=128MiB -o "$work/larger" "$here/main.go"
[ "$("$work/larger" a b c d 2>&1)" = "$enough" ]
# More than the default, but less than `main` has anyway.
[ "$(ZGOSTACK=1MiB "$program" 2>&1)" = '50000 7' ]

for size in 1KiB 2GiB much ''; do
    code=0
    ZGOSTACK=$size "$program" >"$work/output" 2>&1 || code=$?
    [ "$code: $(cat "$work/output")" = '2: fatal error: malformed ZGOSTACK; it has to be a size from 64KiB to 1GiB, such as 512KiB' ] || fail "ZGOSTACK=$size ends with $code"
    ! "$1" build "-stack=$size" -o "$work/none" "$here/main.go" 2>"$work/output" || fail "-stack=$size works"
    grep -q '^zgo build: -stack= needs a size from 64KiB to 1GiB' "$work/output" || fail "-stack=$size has another error"
done

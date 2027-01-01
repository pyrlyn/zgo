#!/bin/sh
# Checks that `zgo build -rcdebug` finds each mistake of main.go, and that it helps
# AddressSanitizer to find those of C.
# test.sh ZGO DIRECTORY
set -eu
zgo=$1
work=$2
here=$(dirname "$0")

for level in 0 2; do
    "$zgo" build "-O$level" -rcdebug -o "$work/main" "$here/main.go"
    for mistake in none 'double free' 'use after free' 'write after free' 'retain after free' 'change after free' outside leak cycle 'leak and cycle'; do
        echo "== $mistake"
        code=0
        "$work/main" "$mistake" 2>&1 || code=$?
        echo "exit $code"
    done | sed -E -e 's/^(\t).*\//\1/' -e 's/ \+0x[0-9a-f]+$//' >"$work/output"
    diff -u "$here/expected" "$work/output"
done

lib=$(dirname "$zgo")/../lib
if nm "$lib/libzgort.a" 2>/dev/null | grep -q 'zgo_check$\|rc\.debug\.'; then
    echo 'the normal runtime has checks of -rcdebug' >&2
    exit 1
fi

cc -fsanitize=address -o "$work/asan" "$here/asan.c" "$lib/libzgort-rcdebug.a" -lpthread -lm
[ "$("$work/asan")" = x ]
if "$work/asan" again >"$work/output" 2>&1; then
    echo 'AddressSanitizer has found nothing' >&2
    exit 1
fi
grep 'AddressSanitizer: use-after-poison' "$work/output"

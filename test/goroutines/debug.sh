#!/bin/sh
# Checks that debuggers show all calls of a goroutine that other ones have interrupted, up
# to the start of its stack and not further.
# debug.sh PROGRAM
set -eu
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
line=$(grep -n 'doNotOptimizeAway(goroutine.current)' "$(dirname "$0")/main.zig" | cut -d : -f 1)

printf '%s\n' stop wait wait wait runFirst run >"$work/expected"

tested=
for debugger in lldb gdb; do
    command -v $debugger >/dev/null || continue
    # Then macOS asks for a password on the screen, and LLDB waits for it.
    if [ $debugger = lldb ] && [ -z "${CI-}" ] && DevToolsSecurity -status 2>/dev/null | grep -q disabled; then
        echo "lldb needs the permission of DevToolsSecurity here" >&2
        continue
    fi
    log=$work/$debugger.txt
    if [ $debugger = lldb ]; then
        lldb -b --no-lldbinit -o "breakpoint set -f main.zig -l $line" -o 'run debug' -o 'script print("calls:")' \
            -o 'thread backtrace' -o 'process kill' "$1" </dev/null >"$log" 2>&1 || true
    else
        gdb -nx -batch -ex 'set debuginfod enabled off' -ex "break main.zig:$line" -ex 'run debug' -ex 'echo calls:\n' \
            -ex backtrace -ex kill "$1" </dev/null >"$log" 2>&1 || true
    fi
    # Not all sessions may debug a program: such as one over SSH on macOS.
    if grep -qE 'attach failed|Not allowed to attach|ptrace: Operation not permitted' "$log"; then
        echo "$debugger cannot start a program here" >&2
        continue
    fi
    # Any other frame stays as it is, and is a difference.
    sed '1,/^calls:/d' "$log" | grep -E '^[ *]*(frame )?#[0-9]+' | sed -E \
        -e 's/^[ *]*frame #[0-9]+: 0x[0-9a-f]+ [^`]*`([a-z_]+\.)*([A-Za-z]+)[ (].*/\2/' \
        -e 's/^#[0-9]+ +(0x[0-9a-f]+ in )?([a-z_]+\.)*([A-Za-z]+) \(.*/\3/' >"$work/calls"
    if ! diff "$work/expected" "$work/calls" >&2; then
        echo "$debugger shows other calls:" >&2
        cat "$log" >&2
        exit 1
    fi
    tested="$tested $debugger"
done
if [ -z "$tested" ]; then
    echo "not tested: no debugger can start a program here" >&2
    # In CI there has to be one.
    [ -z "${CI-}" ]
    exit
fi
echo "tested:$tested"

#!/bin/sh
# Checks that debuggers stop on a line of Go in a program of `zgo build -g`, and
# show the right backtrace, also through inlined calls.
# test.sh ZGO MAIN_GO DIRECTORY
set -eu
zgo=$1
source=$2
work=$3

cat >"$work/expected" <<END
main.point.area main.go:10
main.total-range1.1 main.go:29
main.apply[...] main.go:23
main.total-range1 main.go:28
main.each main.go:16
main.total main.go:27
main.main main.go:37
END

# Prints the name and the place of each frame that is in the program's source.
frames() {
    sed -nE \
        -e 's/^[ *]*frame #[0-9]+: 0x[0-9a-f]+ [^`]*`(.* \[inlined\] )?(main\.[^ (]*).* at (main\.go:[0-9]+).*/\2 \3/p' \
        -e 's/^#[0-9]+ +(0x[0-9a-f]+ in )?(main\.[^ (]*) .* at (.*\/)?(main\.go:[0-9]+)$/\2 \4/p' "$1"
}

tested=
for level in 0 2; do
    program=$work/program$level
    "$zgo" build "-O$level" -g -o "$program" "$source"
    for debugger in lldb gdb; do
        command -v $debugger >/dev/null || continue
        # Then macOS asks for a password on the screen, and LLDB waits for it.
        if [ $debugger = lldb ] && [ -z "${CI-}" ] && DevToolsSecurity -status 2>/dev/null | grep -q disabled; then
            echo "lldb needs the permission of DevToolsSecurity here" >&2
            continue
        fi
        log=$work/$debugger$level.txt
        if [ $debugger = lldb ]; then
            lldb -b --no-lldbinit -o 'breakpoint set -f main.go -l 10' -o run -o 'thread backtrace' -o 'process kill' "$program" </dev/null >"$log" 2>&1 || true
        else
            gdb -nx -batch -ex 'set debuginfod enabled off' -ex 'break main.go:10' -ex run -ex backtrace -ex kill "$program" </dev/null >"$log" 2>&1 || true
        fi
        # Not all sessions may debug a program: such as one over SSH on macOS.
        if grep -qE 'attach failed|Not allowed to attach|ptrace: Operation not permitted' "$log"; then
            echo "$debugger cannot start a program here" >&2
            continue
        fi
        # LLDB shows the frame once more when it stops.
        frames "$log" | uniq >"$log.frames"
        if ! diff "$work/expected" "$log.frames" >&2; then
            echo "$debugger shows another backtrace at -O$level:" >&2
            cat "$log" >&2
            exit 1
        fi
        tested="$tested $debugger-O$level"
    done
done
if [ -z "$tested" ]; then
    echo "not tested: no debugger can start a program here" >&2
    # In CI there has to be one.
    [ -z "${CI-}" ]
    exit
fi
echo "tested:$tested"

#!/bin/sh
# Checks that debuggers stop on a line of Go in a program of `zgo build -g`, and
# show the right backtrace, also through inlined calls, and at -O0 the variables.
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
main.main main.go:62
END

# What the variables have at the two breakpoints. The second stops a second time.
at_first='p scale n'
at_second='i w.len x.len sum warm numbers[1] words.len l->next->value origin'
cat >"$work/values" <<END
(x = 2, y = 3)
1
6
1
3
4
1
36.5
2
2
(x = 7, y = 8)
(x = 7, y = 8)
END

# Prints the values that the debugger has shown.
values() {
    sed -nE -e 's/^\([^)]*\) [^ ]+ = //p' -e 's/^\$[0-9]+ = //p' "$1" | tr '{}' '()'
}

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
        commands=$work/$debugger$level.commands
        if [ $debugger = lldb ]; then
            {
                printf '%s\n' 'breakpoint set -f main.go -l 10' run 'thread backtrace'
                if [ $level = 0 ]; then
                    for variable in $at_first; do echo "frame variable $variable"; done
                    printf '%s\n' 'breakpoint delete 1' 'breakpoint set -f main.go -l 51' continue continue
                    for variable in $at_second; do
                        case $variable in
                            origin) echo "target variable $variable" ;;
                            *) echo "frame variable $variable" ;;
                        esac
                    done
                fi
                echo 'process kill'
            } >"$commands"
            lldb -b --no-lldbinit -s "$commands" "$program" </dev/null >"$log" 2>&1 || true
        else
            {
                printf '%s\n' 'set debuginfod enabled off' 'break main.go:10' run backtrace
                if [ $level = 0 ]; then
                    for variable in $at_first; do echo "print $variable"; done
                    printf '%s\n' 'delete 1' 'break main.go:51' continue continue
                    for variable in $at_second; do echo "print $variable"; done
                fi
                echo kill
            } >"$commands"
            gdb -nx -batch -x "$commands" "$program" </dev/null >"$log" 2>&1 || true
        fi
        # Not all sessions may debug a program: such as one over SSH on macOS.
        if grep -qE 'attach failed|Not allowed to attach|ptrace: Operation not permitted' "$log"; then
            echo "$debugger cannot start a program here" >&2
            continue
        fi
        # LLDB shows the frame once more when it stops, also at the second
        # breakpoint.
        sed '/breakpoint set -f main.go -l 51/,$d' "$log" >"$log.first"
        frames "$log.first" | uniq >"$log.frames"
        if ! diff "$work/expected" "$log.frames" >&2; then
            echo "$debugger shows another backtrace at -O$level:" >&2
            cat "$log" >&2
            exit 1
        fi
        if [ $level = 0 ]; then
            values "$log" >"$log.values"
            if ! diff "$work/values" "$log.values" >&2; then
                echo "$debugger shows other values:" >&2
                cat "$log" >&2
                exit 1
            fi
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

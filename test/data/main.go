// Prints what the functions of a package give or how they panic. main.zig does
// the same with the package as zgo compiled it.
package main

import (
	"bufio"
	"fmt"
	"os"

	"example.com/data/cases"
)

func main() {
	if len(os.Args) > 1 {
		// Without `recover`, for the text and the exit code.
		cases.Make(new(cases.Text), 0, -1, 0)
	}
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	try := func(name string, f func(out *cases.Text) int64, args ...int64) {
		fmt.Fprint(out, name)
		for _, arg := range args {
			fmt.Fprintf(out, " %d", arg)
		}
		fmt.Fprintln(out)
		defer func() {
			if err := recover(); err != nil {
				fmt.Fprintf(out, "panic: %v\nexit 2\n", err)
			}
		}()
		text := new(cases.Text)
		fmt.Fprintf(out, "%s\nexit 0\n", text[:f(text)])
	}
	each := func(name string, f func(out *cases.Text, a, b, c int64) int64, a, b, c int64) {
		for a := range a {
			for b := range b {
				for c := range c {
					try(name, func(out *cases.Text) int64 { return f(out, a, b, c) }, a, b, c)
				}
			}
		}
	}
	// The numbers here are those in main.zig.
	for kind := range int64(12) {
		for _, count := range []int64{0, 1, 2, 5, 17, 100, 255, 256, 257, 1000, 3000} {
			for _, more := range []int64{0, 1, 3, 40, 700, 5000} {
				try("Capacity", func(out *cases.Text) int64 { return cases.Capacity(out, kind, count, more) }, kind, count, more)
			}
		}
	}
	each("Slices", cases.Slices, 15, 8, 8)
	lengths := []int64{-1 << 63, -1, 0, 1, 5, 300, 1 << 50, 1 << 61, 1<<63 - 1}
	for n := range int64(11) {
		for _, length := range lengths {
			for _, capacity := range lengths {
				try("Make", func(out *cases.Text) int64 { return cases.Make(out, n, length, capacity) }, n, length, capacity)
			}
		}
	}
	each("Strings", cases.Strings, 12, 12, 12)
	for _, count := range []int64{0, 1, 7, 8, 9, 31, 32, 33, 500, 512, 513, 1100, 8100, 32000, 32760, 32761, 32768, 32769, 41000} {
		try("Capacities", func(out *cases.Text) int64 { return cases.Capacities(out, count) }, count)
	}
	for _, x := range []int64{-1 << 63, -1, 0, 'a', 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xd800, 0xdfff, 0xe000, 0xffff, 0x10000, 0x10ffff, 0x110000, 1<<32 + 'a', 1<<63 - 1} {
		try("Rune", func(out *cases.Text) int64 { return cases.Rune(out, x) }, x)
	}
	each("Extremes", cases.Extremes, 8, 8, 4)
	for n := range int64(7) {
		for i := range int64(8) {
			try("Equal", func(out *cases.Text) int64 { return cases.Equal(out, n, i) }, n, i)
		}
	}
	each("End", cases.End, 8, 9, 9)
	for n := range int64(6) {
		for i := range int64(8) {
			try("Large", func(out *cases.Text) int64 { return cases.Large(out, n, i) }, n, i)
		}
	}
	for n := range int64(10) {
		for i := range int64(12) {
			try("Counts", func(out *cases.Text) int64 {
				result := cases.Counts(n, i)
				return int64(copy(out[:], fmt.Sprint(result>>8, result&0xff)))
			}, n, i)
		}
	}
}

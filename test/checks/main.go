// Prints what the functions of a package give or how they panic. main.zig does
// the same with the package as zgo compiled it.
package main

import (
	"bufio"
	"fmt"
	"os"

	"example.com/checks/cases"
)

func input() *cases.Input {
	number := int64(77)
	ints := []int64{1, 2, 3, 4, 5}[:4]
	return &cases.Input{
		Ints: ints,
		Smalls: []cases.Small{
			{A: 1, P: &number, F: 1.5, Half: [3]cases.Point{{1, 2}, {3, 4}, {5, 6}}},
			{A: -2, B: true, F: -8, Half: [3]cases.Point{{7, 8}, {9, 10}, {11, 12}}},
			{A: 3},
		},
		Empties: make([]struct{}, 3, 6),
		Text:    "h\xc3\xa9ll\xff",
		Array:   &[5]int16{10, -20, 30, -40, 50},
		Small:   &cases.Small{A: 1, P: &number, B: true, Half: [3]cases.Point{{1, 2}, {3, 4}, {5, 6}}},
		Anys:    [9]any{nil, 42, cases.Point{X: 3, Y: 4}, &number, cases.One{P: &number}, cases.Number(9), "text", ints, [3]int32{1, 2, 3}},
		Shape:   &cases.Square{Side: 6},
		Bytes:   [7]uint8{1, 2, 3, 4, 5, 6, 200},
	}
}

func main() {
	if len(os.Args) > 1 {
		// Without `recover`, for the text and the exit code.
		switch os.Args[1] {
		case "Index":
			cases.Index(input(), 0, 4)
		case "Slice":
			cases.Slice(input(), 0, 2, 1, 4)
		case "Pointer":
			cases.Pointer(input(), 0, 0)
		case "Assert":
			cases.Assert(input(), 0, 2)
		case "Call":
			cases.Call(input(), 3, 1)
		case "Dynamic":
			cases.Dynamic(input(), 3, 7)
		case "Defer":
			cases.Defer(input(), 1, 1)
		case "Range":
			cases.Range(input(), 0, 1)
		}
	}
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	try := func(name string, f func(in *cases.Input, n int64) int64, n int64, args ...int64) {
		fmt.Fprintf(out, "%s %d", name, n)
		for _, arg := range args {
			fmt.Fprintf(out, " %d", arg)
		}
		fmt.Fprintln(out)
		defer func() {
			if err := recover(); err != nil {
				fmt.Fprintf(out, "panic: %v\nexit 2\n", err)
			}
		}()
		fmt.Fprintf(out, "%d\nexit 0\n", f(input(), n))
	}
	// The numbers here are those in main.zig.
	for n := range int64(22) {
		for _, i := range []int64{-1 << 63, -1, 0, 1, 2, 3, 4, 5, 9, 200, 1 << 61, 1<<63 - 1} {
			try("Index", func(in *cases.Input, n int64) int64 { return cases.Index(in, n, i) }, n, i)
		}
	}
	bounds := []int64{-2, 0, 2, 4, 5, 6}
	for n := range int64(17) {
		for _, i := range bounds {
			for _, j := range bounds {
				for _, k := range bounds {
					if k != 0 && n != 0 && n != 1 && n != 5 && n != 6 && n != 13 {
						continue
					}
					try("Slice", func(in *cases.Input, n int64) int64 { return cases.Slice(in, n, i, j, k) }, n, i, j, k)
				}
			}
		}
	}
	for n := range int64(17) {
		for i := range int64(6) {
			try("Pointer", func(in *cases.Input, n int64) int64 { return cases.Pointer(in, n, i) }, n, i)
		}
	}
	for n := range int64(20) {
		for i := range int64(9) {
			try("Assert", func(in *cases.Input, n int64) int64 { return cases.Assert(in, n, i) }, n, i)
		}
	}
	for n := range int64(9) {
		for i := range int64(2) {
			try("Range", func(in *cases.Input, n int64) int64 { return cases.Range(in, n, i) }, n, i)
		}
	}
	for n := range int64(6) {
		for i := range int64(3) {
			try("Defer", func(in *cases.Input, n int64) int64 { return cases.Defer(in, n, i) }, n, i)
		}
	}
	for n := range int64(12) {
		for i := range int64(2) {
			try("Call", func(in *cases.Input, n int64) int64 { return cases.Call(in, n, i) }, n, i)
		}
	}
	for n := range int64(19) {
		for i := range int64(9) {
			try("Dynamic", func(in *cases.Input, n int64) int64 { return cases.Dynamic(in, n, i) }, n, i)
		}
	}
}

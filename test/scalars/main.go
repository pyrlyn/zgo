// Prints what the functions of a package give for many values. main.zig does
// the same with the package as zgo compiled it.
package main

import (
	"bufio"
	"fmt"
	"math"
	"os"

	"example.com/scalars/cases"
	"example.com/scalars/ops"
)

func main() {
	if len(os.Args) > 1 {
		failing := map[string]func(x, y uint64) uint64{
			"Divide": cases.Divide, "Remainder": cases.Remainder, "Left": cases.Left, "Right": cases.Right,
		}[os.Args[1]]
		y := uint64(0)
		if os.Args[1] == "Left" || os.Args[1] == "Right" {
			y--
		}
		fmt.Println(failing(1, y))
		return
	}

	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	line := func(name string, result uint64, args ...uint64) {
		fmt.Fprintf(out, "%s %d = %x\n", name, args, result)
	}
	float := func(name string, result float64, args ...uint64) {
		bits := math.Float64bits(result)
		if math.IsNaN(result) {
			bits = 1 // The bits of a NaN depend on the processor.
		}
		line(name, bits, args...)
	}
	// The numbers of values here are the limits in main.zig.
	each(func(a []uint64) { line("Integer", cases.Integer(a[0], a[1], a[2], a[3]), a...) }, ops.Kinds, ops.IntegerOps, ops.Edges, ops.Edges)
	each(func(a []uint64) { line("Shift", cases.Shift(a[0], a[1], a[2], a[3], a[4]), a...) }, ops.Kinds, ops.Kinds, 2, ops.Edges, ops.Counts)
	each(func(a []uint64) { line("Convert", cases.Convert(a[0], a[1], a[2]), a...) }, ops.Kinds, ops.Kinds, ops.Edges)
	each(func(a []uint64) { float("ToFloat", cases.ToFloat(a[0], a[1], a[2]), a...) }, 10, 2, ops.Edges)
	each(func(a []uint64) { line("FromFloat", cases.FromFloat(a[0], a[1], a[2]), a...) }, 2, ops.Kinds, 14)
	each(func(a []uint64) { line("Large", cases.Large(a[0]), a...) }, 6)
	each(func(a []uint64) { float("Float", cases.Float(a[0], a[1], a[2], a[3]), a...) }, 2, ops.FloatOps, ops.FloatEdges, ops.FloatEdges)
	each(func(a []uint64) {
		float("ComplexReal", cases.ComplexReal(a[0], a[1], a[2], a[3], a[4], a[5]), a...)
		float("ComplexImag", cases.ComplexImag(a[0], a[1], a[2], a[3], a[4], a[5]), a...)
	}, 2, ops.ComplexOps, ops.Parts, ops.Parts, ops.Parts, ops.Parts)
	each(func(a []uint64) { line("Constant", cases.Constant(a[0], a[1]), a...) }, 22, 256)
	each(func(a []uint64) { line("Constant", cases.Constant(a[0], a[1]<<62+a[1]), a...) }, 22, 4)
	each(func(a []uint64) { line("Control", cases.Control(a[0], a[1]), a...) }, 9, 20)
}

// each calls f with every list of numbers below the limits.
func each(f func([]uint64), limits ...uint64) {
	args := make([]uint64, len(limits))
	for {
		f(args)
		i := len(args) - 1
		for ; i >= 0; i-- {
			if args[i]++; args[i] < limits[i] {
				break
			}
			args[i] = 0
		}
		if i < 0 {
			return
		}
	}
}

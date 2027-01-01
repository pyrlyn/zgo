// stderr

// Package math has no assembly here. Stock Go joins some multiplications and additions on
// arm64, so only the results of single operations have the same bits.
package main

import (
	"math"
	"math/bits"
)

var values = []float64{
	0, math.Copysign(0, -1), 0.5, -0.5, 1, -1, 1.5, 2.5, -2.5, 3.7, 1e10, -1e-10, 1 << 52, 1<<53 + 2, 4503599627370497.5,
	math.MaxFloat64, math.SmallestNonzeroFloat64, 1e-310, math.Inf(1), math.Inf(-1), math.NaN(),
}

// show prints the bits, and one number for everything that is not a number.
func show(x float64) {
	if math.IsNaN(x) {
		print(" NaN")
		return
	}
	print(" ", math.Float64bits(x))
}

// near prints twelve digits.
func near(name string, x float64) {
	if x == 0 || math.IsInf(x, 0) || math.IsNaN(x) {
		println(name, x)
		return
	}
	digits := math.Pow(10, 11-math.Floor(math.Log10(math.Abs(x))))
	println(name, int64(math.Round(x*digits)))
}

func try(name string, f func()) {
	defer func() { println(name, recover().(error).Error()) }()
	f()
}

func main() {
	exact := []struct {
		name string
		f    func(float64) float64
	}{
		{"sqrt", math.Sqrt}, {"floor", math.Floor}, {"ceil", math.Ceil}, {"trunc", math.Trunc}, {"round", math.Round},
		{"even", math.RoundToEven}, {"abs", math.Abs},
	}
	for _, e := range exact {
		print(e.name)
		for _, x := range values {
			show(e.f(x))
		}
		println()
	}
	for _, x := range values {
		print("with ", x)
		for _, y := range values {
			show(math.Max(x, y))
			show(math.Min(x, y))
			show(math.Mod(x, y))
			show(math.FMA(x, y, 1))
			show(math.Copysign(x, y))
		}
		println()
	}
	show(math.FMA(1+0x1p-52, 1+0x1p-52, -1))
	println()

	others := []struct {
		name string
		f    func(float64) float64
	}{
		{"sin", math.Sin}, {"cos", math.Cos}, {"tan", math.Tan}, {"asin", math.Asin}, {"acos", math.Acos}, {"atan", math.Atan},
		{"sinh", math.Sinh}, {"cosh", math.Cosh}, {"tanh", math.Tanh}, {"asinh", math.Asinh}, {"acosh", math.Acosh},
		{"atanh", math.Atanh}, {"exp", math.Exp}, {"exp2", math.Exp2}, {"expm1", math.Expm1}, {"log", math.Log},
		{"log2", math.Log2}, {"log1p", math.Log1p}, {"cbrt", math.Cbrt}, {"erf", math.Erf}, {"gamma", math.Gamma},
	}
	for _, o := range others {
		for _, x := range []float64{-1.5, 0, 0.25, 0.75, 1, 2.25, 9, 1000, math.Inf(1), math.NaN()} {
			near(o.name, o.f(x))
		}
	}
	near("hypot", math.Hypot(3e200, 4e200))
	near("pow", math.Pow(1.5, 7.25))
	near("atan2", math.Atan2(-1, -2))

	high, low := bits.Mul64(1<<63+5, 12345)
	println(high, low, bits.Len64(low), bits.TrailingZeros64(low), bits.OnesCount64(high^low), bits.Reverse64(low))
	quotient, rest := bits.Div64(3, 7, 11)
	println(quotient, rest)
	zero := uint64(0)
	try("divide", func() { bits.Div64(1, 2, zero) })
	try("overflow", func() { bits.Div64(5, 2, zero+3) })
}

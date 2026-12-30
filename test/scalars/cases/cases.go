// Package cases has functions that a program can call for many values.
package cases

import "example.com/scalars/ops"

type degrees int16

func integer[T ops.Integer](op, x, y uint64) uint64 {
	return ops.Arithmetic(op, ops.Edge[T](x), ops.Edge[T](y))
}

func Integer(kind, op, x, y uint64) uint64 {
	switch kind {
	case 0:
		return integer[int8](op, x, y)
	case 1:
		return integer[int16](op, x, y)
	case 2:
		return integer[int32](op, x, y)
	case 3:
		return integer[int64](op, x, y)
	case 4:
		return integer[int](op, x, y)
	case 5:
		return integer[uint8](op, x, y)
	case 6:
		return integer[uint16](op, x, y)
	case 7:
		return integer[uint32](op, x, y)
	case 8:
		return integer[uint64](op, x, y)
	case 9:
		return integer[uint](op, x, y)
	case 10:
		return integer[uintptr](op, x, y)
	}
	return integer[degrees](op, x, y)
}

func shift[T ops.Integer](count, op, x, y uint64) uint64 {
	v := ops.Edge[T](x)
	switch count {
	case 0:
		return ops.Shift[T, int8](op, v, y)
	case 1:
		return ops.Shift[T, int16](op, v, y)
	case 2:
		return ops.Shift[T, int32](op, v, y)
	case 3:
		return ops.Shift[T, int64](op, v, y)
	case 4:
		return ops.Shift[T, int](op, v, y)
	case 5:
		return ops.Shift[T, uint8](op, v, y)
	case 6:
		return ops.Shift[T, uint16](op, v, y)
	case 7:
		return ops.Shift[T, uint32](op, v, y)
	case 8:
		return ops.Shift[T, uint64](op, v, y)
	case 9:
		return ops.Shift[T, uint](op, v, y)
	case 10:
		return ops.Shift[T, uintptr](op, v, y)
	}
	return ops.Shift[T, degrees](op, v, y)
}

func Shift(kind, count, op, x, y uint64) uint64 {
	switch kind {
	case 0:
		return shift[int8](count, op, x, y)
	case 1:
		return shift[int16](count, op, x, y)
	case 2:
		return shift[int32](count, op, x, y)
	case 3:
		return shift[int64](count, op, x, y)
	case 4:
		return shift[int](count, op, x, y)
	case 5:
		return shift[uint8](count, op, x, y)
	case 6:
		return shift[uint16](count, op, x, y)
	case 7:
		return shift[uint32](count, op, x, y)
	case 8:
		return shift[uint64](count, op, x, y)
	case 9:
		return shift[uint](count, op, x, y)
	case 10:
		return shift[uintptr](count, op, x, y)
	}
	return shift[degrees](count, op, x, y)
}

func Convert(from, to, x uint64) uint64 {
	switch from {
	case 0:
		return ops.Convert(to, ops.Edge[int8](x))
	case 1:
		return ops.Convert(to, ops.Edge[int16](x))
	case 2:
		return ops.Convert(to, ops.Edge[int32](x))
	case 3:
		return ops.Convert(to, ops.Edge[int64](x))
	case 4:
		return ops.Convert(to, ops.Edge[int](x))
	case 5:
		return ops.Convert(to, ops.Edge[uint8](x))
	case 6:
		return ops.Convert(to, ops.Edge[uint16](x))
	case 7:
		return ops.Convert(to, ops.Edge[uint32](x))
	case 8:
		return ops.Convert(to, ops.Edge[uint64](x))
	case 9:
		return ops.Convert(to, ops.Edge[uint](x))
	case 10:
		return ops.Convert(to, ops.Edge[uintptr](x))
	}
	return ops.Convert(to, ops.Edge[degrees](x))
}

func ToFloat(from, single, x uint64) float64 {
	switch from {
	case 0:
		return ops.ToFloat(single, ops.Edge[int8](x))
	case 1:
		return ops.ToFloat(single, ops.Edge[int16](x))
	case 2:
		return ops.ToFloat(single, ops.Edge[int32](x))
	case 3:
		return ops.ToFloat(single, ops.Edge[int64](x))
	case 4:
		return ops.ToFloat(single, ops.FloatEdge[float32](x))
	case 5:
		return ops.ToFloat(single, ops.Edge[uint8](x))
	case 6:
		return ops.ToFloat(single, ops.Edge[uint16](x))
	case 7:
		return ops.ToFloat(single, ops.Edge[uint32](x))
	case 8:
		return ops.ToFloat(single, ops.Edge[uint64](x))
	}
	return ops.ToFloat(single, ops.FloatEdge[float64](x))
}

// FromFloat converts numbers that fit into every integer type.
func FromFloat(single, to, x uint64) uint64 {
	f := float64(x) * 9.75
	if x == 0 {
		f = -0.75
	}
	if single != 0 {
		return ops.Convert(to, float32(f))
	}
	return ops.Convert(to, f)
}

// Large converts numbers that fit into few integer types.
func Large(i uint64) uint64 {
	big, small := 1.8e19, float32(-9.2e18)
	switch i {
	case 0:
		return uint64(big)
	case 1:
		return uint64(int64(small))
	case 2:
		return uint64(int64(-big / 2))
	case 3:
		return uint64(uint32(big / (1 << 32)))
	case 4:
		return uint64(int32(small / (1 << 32)))
	}
	return uint64(float32(big))
}

func square(x float64) float64 { return x * x }

// Saturate has what Go leaves to the compiler: conversions of numbers out of
// range, and whether it fuses a multiplication with an addition.
func Saturate(i uint64) uint64 {
	big, zero := 1e30, 0.0
	switch i {
	case 0:
		return uint64(int64(big))
	case 1:
		return uint64(int64(-big))
	case 2:
		return uint64(-big)
	case 3:
		return uint64(big)
	case 4:
		return uint64(uint8(big))
	case 5:
		return uint64(int8(-big))
	case 6:
		x := float64(i) / 60
		return ops.Bit(x*x-square(x) == 0)
	}
	return uint64(int32(zero * (1 / zero)))
}

func Float(single, op, x, y uint64) float64 {
	if single != 0 {
		return ops.FloatArithmetic(op, ops.FloatEdge[float32](x), ops.FloatEdge[float32](y))
	}
	return ops.FloatArithmetic(op, ops.FloatEdge[float64](x), ops.FloatEdge[float64](y))
}

func complexes(single, op, a, b, c, d uint64) (float64, float64) {
	x := complex(ops.ComplexPart(a), ops.ComplexPart(b))
	y := complex(ops.ComplexPart(c), ops.ComplexPart(d))
	r, i := ops.ComplexArithmetic(op, x, y)
	if single != 0 {
		r, i = ops.ComplexArithmetic(op, complex64(x), complex64(y))
	}
	if c == ops.Parts-1 || d == ops.Parts-1 {
		// A division can give zeros with the sign of the NaN, which depends on
		// the processor.
		r += 0
		i += 0
	}
	return r, i
}

func ComplexReal(single, op, a, b, c, d uint64) float64 {
	r, _ := complexes(single, op, a, b, c, d)
	return r
}

func ComplexImag(single, op, a, b, c, d uint64) float64 {
	_, i := complexes(single, op, a, b, c, d)
	return i
}

const (
	large    = 1<<63 + 5
	fraction = 0.1
)

// Constant has operations with a constant.
func Constant(i, v uint64) uint64 {
	n := int64(v)
	b := int8(v)
	switch i {
	case 0:
		return v + large
	case 1:
		return uint64(n / -1)
	case 2:
		return uint64(n % -1)
	case 3:
		return uint64(b / -1)
	case 4:
		return uint64(b % -1)
	case 5:
		return uint64(n / 10)
	case 6:
		return v / 10
	case 7:
		return uint64(b % 7)
	case 8:
		return v << 64
	case 9:
		return uint64(n >> 64)
	case 10:
		return uint64(b << 7)
	case 11:
		return uint64(b >> 200)
	case 12:
		return uint64(uint8(v) >> 3)
	case 13:
		return v &^ 0xff
	case 14:
		return ops.Bit(b == -128)
	case 15:
		return ops.Bit(uint16(v) > 65000)
	case 16:
		return uint64(float64(b)*fraction + 100)
	case 17:
		return uint64(uint16(v)*40000 + 65535)
	case 18:
		return 1 << (v & 63)
	case 19:
		return ops.Bit(real(complex(float32(b), 2)) < 1)
	case 20:
		return uint64(uint32(v) * 0xffffffff)
	}
	return uint64(-n * 3)
}

func divmod(x, y uint64) (quotient, remainder uint64) {
	quotient = x / y
	remainder = x - quotient*y
	return
}

// More results than fit into registers.
func many(a uint8, b float32, c int64, d bool, e complex128, f int16, g, h, i, j, k uint64, l float64) (float64, uint64, bool, int16, complex64, int64, uint8, float32, uint64, uint64) {
	return l + real(e), g - h*i + j ^ k, !d, -f, complex64(e), c * 2, a + 250, b / 2, h, i
}

func fibonacci(n uint64) uint64 {
	a, b := uint64(0), uint64(1)
	for range n {
		a, b = b, a+b
	}
	return a
}

func ackermann(m, n uint64) uint64 {
	if m == 0 {
		return n + 1
	}
	if n == 0 {
		return ackermann(m-1, 1)
	}
	return ackermann(m-1, ackermann(m, n-1))
}

func even(n uint64) bool { return n == 0 || odd(n-1) }
func odd(n uint64) bool  { return n != 0 && even(n-1) }

func primes(limit uint64) uint64 {
	found := uint64(0)
next:
	for n := uint64(2); n < limit; n++ {
		for d := uint64(2); d*d <= n; d++ {
			if n%d == 0 {
				continue next
			}
		}
		found++
	}
	return found
}

// rotate has values that change places in a loop.
func rotate(n uint64) uint64 {
	a, b, c := int32(1), int32(2), int32(3)
	for i := uint64(0); i < n; i++ {
		a, b, c = c, a, b
		if i%4 == 3 {
			a, b = b, a
		}
	}
	return uint64(a)*100 + uint64(b)*10 + uint64(c)
}

func newton(x float64) float64 {
	guess := x
	for {
		next := (guess + x/guess) * 0.5
		if next == guess || next-guess < 1e-3 && guess-next < 1e-3 {
			return float64(uint64(next + 0.5))
		}
		guess = next
	}
}

func Control(i, n uint64) uint64 {
	switch i {
	case 0:
		return fibonacci(n)
	case 1:
		return ackermann(2, n)
	case 2:
		return ops.Bit(even(n))
	case 3:
		return primes(n * 10)
	case 4:
		return rotate(n)
	case 5:
		q, r := divmod(n*1000, 7)
		return q*10 + r
	case 6:
		a, b, c, d, e, f, g, h, i, j := many(uint8(n), 2.5, -3, n > 4, complex(1.5, 2), 9, n, 2, 3, 4, 5, 0.25)
		return uint64(a*4) + b + ops.Bit(c) + uint64(d) + uint64(real(e)*2+imag(e)) + uint64(f) + uint64(g) + uint64(h*4) + i<<8 + j<<16
	case 7:
		return ops.Here(n)
	}
	return uint64(newton(float64(n*n) + 1))
}

func Divide(x, y uint64) uint64 { return x / y }

func Remainder(x, y uint64) uint64 { return uint64(int8(x) % int8(y)) }

func Left(x, y uint64) uint64 { return x << int64(y) }

func Right(x, y uint64) uint64 { return x >> int8(y) }

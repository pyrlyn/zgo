// Package ops has generic functions, of which other packages make instances.
package ops

type Integer interface {
	~int8 | ~int16 | ~int32 | ~int64 | ~int | ~uint8 | ~uint16 | ~uint32 | ~uint64 | ~uint | ~uintptr
}

type Float interface{ ~float32 | ~float64 }

type Number interface{ Integer | Float }

type Complex interface{ ~complex64 | ~complex128 }

const Edges = 16

// Edge returns one of the values at which integers of the type are special.
func Edge[T Integer](i uint64) T {
	top := T(1)
	for top<<1 != 0 {
		top <<= 1
	}
	switch i {
	case 0:
		return 0
	case 1:
		return 1
	case 2:
		return 2
	case 3:
		return 3
	case 4:
		return 7
	case 5:
		return 10
	case 6:
		return 85
	case 7:
		return 100
	case 8:
		return top
	case 9:
		return top + 1
	case 10:
		return top >> 1
	case 11:
		return ^top
	case 12:
		return ^top - 1
	case 13:
		return ^T(0)
	case 14:
		return ^T(1)
	}
	return ^T(6)
}

const IntegerOps = 19

// Arithmetic does not divide by zero.
func Arithmetic[T Integer](op uint64, x, y T) uint64 {
	switch op {
	case 0:
		return uint64(x + y)
	case 1:
		return uint64(x - y)
	case 2:
		return uint64(x * y)
	case 3:
		if y != 0 {
			return uint64(x / y)
		}
	case 4:
		if y != 0 {
			return uint64(x % y)
		}
	case 5:
		return uint64(x & y)
	case 6:
		return uint64(x | y)
	case 7:
		return uint64(x ^ y)
	case 8:
		return uint64(x &^ y)
	case 9:
		return uint64(-x)
	case 10:
		return uint64(^x)
	case 11:
		return Bit(x == y)
	case 12:
		return Bit(x != y)
	case 13:
		return Bit(x < y)
	case 14:
		return Bit(x <= y)
	case 15:
		return Bit(x > y)
	case 16:
		return Bit(x >= y)
	case 17:
		return Bit(!(x < y && y < x+1) || x == 0)
	case 18:
		// The results of the operations have to wrap before their next use.
		return uint64((x+y)/3) ^ uint64((x*y)>>1) ^ Bit(x+1 > x)
	}
	return 0
}

func Bit(b bool) uint64 {
	if b {
		return 1
	}
	return 0
}

const Counts = 20

func count(i uint64) uint64 {
	switch i {
	case 0, 1, 2, 3:
		return i
	case 4:
		return 7
	case 5:
		return 8
	case 6:
		return 9
	case 7:
		return 15
	case 8:
		return 16
	case 9:
		return 17
	case 10:
		return 31
	case 11:
		return 32
	case 12:
		return 33
	case 13:
		return 63
	case 14:
		return 64
	case 15:
		return 65
	case 16:
		return 127
	case 17:
		return 255
	case 18:
		return 1 << 32
	}
	return 1<<63 + 1
}

// Shift does not shift by a negative number.
func Shift[T, C Integer](op uint64, x T, i uint64) uint64 {
	n := C(count(i))
	if n < 0 {
		return 0
	}
	if op == 0 {
		return uint64(x << n)
	}
	return uint64(x >> n)
}

const FloatEdges = 16

func FloatEdge[T Float](i uint64) T {
	var zero T
	switch i {
	case 0:
		return zero
	case 1:
		return -zero
	case 2:
		return 1
	case 3:
		return -1
	case 4:
		return 0.1
	case 5:
		return 1.5
	case 6:
		return 1e10
	case 7:
		return 1e-40
	case 8:
		return 3.4e38
	case 9:
		return -3.4e38
	case 10:
		return 16777217
	case 11:
		return 1 / zero
	case 12:
		return -1 / zero
	case 13:
		return zero * (1 / zero)
	case 14:
		return 1.0 / 3
	}
	return 5e-324 + 1e-45
}

const FloatOps = 11

func FloatArithmetic[T Float](op uint64, x, y T) float64 {
	switch op {
	case 0:
		return float64(x + y)
	case 1:
		return float64(x - y)
	case 2:
		return float64(x * y)
	case 3:
		return float64(x / y)
	case 4:
		return float64(-x)
	case 5:
		return float64(Bit(x == y))
	case 6:
		return float64(Bit(x != y))
	case 7:
		return float64(Bit(x < y))
	case 8:
		return float64(Bit(x <= y))
	case 9:
		return float64(Bit(x > y))
	}
	return float64(Bit(x >= y))
}

// Parts is the number of values of ComplexPart, of which the last is a NaN.
const Parts = 8

// The products, sums and quotients of these are exact, so it makes no
// difference whether the compiler fuses them.
func part(i uint64) float64 {
	zero := 0.0
	switch i {
	case 0:
		return zero
	case 1:
		return -zero
	case 2:
		return 1
	case 3:
		return -2
	case 4:
		return 0.5
	case 5:
		return 1 / zero
	case 6:
		return -1 / zero
	}
	return zero * (1 / zero)
}

const ComplexOps = 8

func ComplexArithmetic[T Complex](op uint64, x, y T) (float64, float64) {
	switch op {
	case 0:
		x += y
	case 1:
		x -= y
	case 2:
		x *= y
	case 3:
		x /= y
	case 4:
		x = -x
	case 5:
		return float64(Bit(x == y)), float64(Bit(x != y))
	case 6:
		x = +y
	case 7:
		x = y * 2i
	}
	z := complex128(x)
	return real(z), imag(z)
}

func ComplexPart(i uint64) float64 { return part(i) }

// Kinds is the number of integer types, with one that has a name.
const Kinds = 12

func Convert[T Number](kind uint64, x T) uint64 {
	switch kind {
	case 0:
		return uint64(int8(x))
	case 1:
		return uint64(int16(x))
	case 2:
		return uint64(int32(x))
	case 3:
		return uint64(int64(x))
	case 4:
		return uint64(int(x))
	case 5:
		return uint64(uint8(x))
	case 6:
		return uint64(uint16(x))
	case 7:
		return uint64(uint32(x))
	case 8:
		return uint64(x)
	case 9:
		return uint64(uint(x))
	}
	return uint64(uintptr(x))
}

func ToFloat[T Number](single uint64, x T) float64 {
	if single != 0 {
		return float64(float32(x))
	}
	return float64(x)
}

// Here gives this package instances that another one has too.
func Here(i uint64) uint64 {
	return Arithmetic(i, Edge[int8](i), Edge[int8](i+1)) + Shift[int8, uint8](0, Edge[int8](i), i)
}

// Same makes an instance that the package cases makes too. The linker has to
// keep one of them. Zig's linker for Mach-O accepts two hidden functions with
// one name in any case, but the one for ELF does not.
func Same(i uint64) int64 { return Edge[int64](i) }

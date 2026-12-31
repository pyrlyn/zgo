// stderr

// The builtins print and println, whose formats differ from those of fmt.
package main

type named float32

type pair struct{ a, b any }

var (
	zero    float64
	minus   = -1 * zero
	biggest = 1.7976931348623157e+308
	numbers = [...]float64{
		0, 1, -1, 0.5, 0.1, 1.0 / 3, 100000, 999999, 999999.5, 1000000, 1234567, 123456789, 0.001, 0.0001, 0.00012345,
		0.00001, 0.000099999, 1e20, 1e21, 1e22, 1e100, 1e-100, 5e-324, 2.2250738585072014e-308, 1.7976931348623157e+308,
		3.141592653589793, 2.718281828459045, 9007199254740993, 4503599627370496.5, 1e23, 8.5e15,
	}
)

func main() {
	print()
	println()
	print("a", 1, true, "b", '\n', "\n")
	println("a", "", "b\x00c", false, 'x')

	println(int8(-128), int16(-32768), int32(-2147483648), int64(-9223372036854775808), -1)
	println(uint8(255), uint16(65535), uint32(4294967295), uint64(18446744073709551615), uintptr(4096))

	for _, x := range numbers {
		println(x, -x, float32(x), named(-x))
	}
	println(1/zero, -1/zero, zero*(1/zero), minus, biggest*10, float32(1/zero))

	println(complex(1, 2), complex(-1.5, -2.5), complex64(complex(0.1, 1e10)))
	println(complex(1/zero, -1/zero), complex(zero*(1/zero), zero*(1/zero)), complex(0, -zero), complex(0, minus))

	var (
		pointer *int
		m       map[string]int
		c       chan int
		f       func()
		s       []int
		empty   any
		err     error
		both    pair
	)
	println(pointer, m, c, f, s, empty, err, both.a)
	println(len(numbers), cap(s))
}

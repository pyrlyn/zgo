// Package fmt has what the tests of the standard library use of Go's package fmt, which needs
// package reflect. It knows the basic types, slices of them, errors and types with a method
// String, and prints the name of its type for every other value.
package fmt

import (
	"errors"
	"internal/reflectlite"
	"io"
	"strconv"
	"unicode/utf8"
)

// A Stringer is a value with a text.
type Stringer interface{ String() string }

func Sprintf(format string, args ...any) string {
	var out []byte
	for i := 0; i < len(format); i++ {
		if format[i] != '%' {
			out = append(out, format[i])
			continue
		}
		f := directive{width: -1, precision: -1}
		i++
	flags:
		for ; i < len(format); i++ {
			switch format[i] {
			case '-':
				f.minus = true
			case '+':
				f.plus = true
			case '#':
				f.sharp = true
			case ' ':
				f.space = true
			case '0':
				f.zero = true
			default:
				break flags
			}
		}
		number := func() (n int) {
			if i < len(format) && format[i] == '*' {
				i++
				n, args = args[0].(int), args[1:]
				return n
			}
			for ; i < len(format) && '0' <= format[i] && format[i] <= '9'; i++ {
				n = n*10 + int(format[i]-'0')
			}
			return n
		}
		if i < len(format) && (format[i] == '*' || '0' <= format[i] && format[i] <= '9') {
			f.width = number()
		}
		if i < len(format) && format[i] == '.' {
			i++
			f.precision = number()
		}
		if i == len(format) {
			return string(append(out, "%!(NOVERB)"...))
		}
		if format[i] == '%' {
			out = append(out, '%')
			continue
		}
		f.verb = format[i]
		if len(args) == 0 {
			out = append(out, "%!"+format[i:i+1]+"(MISSING)"...)
			continue
		}
		text := f.format(args[0])
		args = args[1:]
		pad := f.width - utf8.RuneCountInString(text)
		for ; pad > 0 && !f.minus; pad-- {
			if f.zero {
				out = append(out, '0')
			} else {
				out = append(out, ' ')
			}
		}
		out = append(out, text...)
		for ; pad > 0; pad-- {
			out = append(out, ' ')
		}
	}
	return string(out)
}

type directive struct {
	minus, plus, sharp, space, zero bool
	width, precision                int
	verb                            byte
}

func (f directive) format(value any) string {
	if f.verb == 'T' {
		if value == nil {
			return "<nil>"
		}
		return reflectlite.TypeOf(value).String()
	}
	switch v := value.(type) {
	case nil:
		return "<nil>"
	case bool:
		return strconv.FormatBool(v)
	case int:
		return f.integer(uint64(max(v, -v)), v < 0)
	case int8:
		return f.integer(uint64(max(int64(v), -int64(v))), v < 0)
	case int16:
		return f.integer(uint64(max(int64(v), -int64(v))), v < 0)
	case int32:
		return f.integer(uint64(max(int64(v), -int64(v))), v < 0)
	case int64:
		return f.integer(uint64(max(v, -v)), v < 0)
	case uint:
		return f.integer(uint64(v), false)
	case uint8:
		return f.integer(uint64(v), false)
	case uint16:
		return f.integer(uint64(v), false)
	case uint32:
		return f.integer(uint64(v), false)
	case uint64:
		return f.integer(v, false)
	case uintptr:
		return f.integer(uint64(v), false)
	case float32:
		return f.float(float64(v), 32)
	case float64:
		return f.float(v, 64)
	case complex64:
		return f.complex(complex128(v), 32)
	case complex128:
		return f.complex(v, 64)
	case string:
		return f.string(v)
	case []byte:
		if f.verb == 'v' || f.verb == 'd' {
			return list(f, v)
		}
		return f.string(string(v))
	case error:
		return f.string(v.Error())
	case Stringer:
		return f.string(v.String())
	case []string:
		return list(f, v)
	case []int:
		return list(f, v)
	case []rune:
		return list(f, v)
	case []float64:
		return list(f, v)
	case []uint16:
		return list(f, v)
	case []uint64:
		return list(f, v)
	}
	return "(" + reflectlite.TypeOf(value).String() + ")"
}

func list[E any](f directive, values []E) string {
	text := "["
	for i, v := range values {
		if i > 0 {
			text += " "
		}
		text += f.format(v)
	}
	return text + "]"
}

func (f directive) integer(v uint64, negative bool) string {
	sign := ""
	if negative {
		sign = "-"
	} else if f.plus && f.verb != 'U' && f.verb != 'q' && f.verb != 'c' {
		sign = "+"
	}
	digits := func(base int, prefix string) string {
		text := strconv.FormatUint(v, base)
		for len(text) < f.precision || f.zero && len(sign)+len(text) < f.width {
			text = "0" + text
		}
		if f.sharp {
			text = prefix + text
		}
		return sign + text
	}
	switch f.verb {
	case 'x':
		return digits(16, "0x")
	case 'X':
		text := []byte(digits(16, "0X"))
		for i, b := range text {
			if 'a' <= b && b <= 'f' {
				text[i] = b - 'a' + 'A'
			}
		}
		return string(text)
	case 'o':
		return digits(8, "0")
	case 'b':
		return digits(2, "0b")
	case 'c':
		return string(rune(v))
	case 'q':
		return strconv.QuoteRune(rune(v))
	case 'U':
		f.verb, f.precision = 'X', max(f.precision, 4)
		sharp := f.sharp
		f.sharp, f.plus = false, false
		text := "U+" + f.integer(v, false)
		if sharp {
			text += " '" + string(rune(v)) + "'"
		}
		return text
	}
	return digits(10, "")
}

func (f directive) float(v float64, bits int) string {
	verb := f.verb
	if verb == 'v' {
		verb = 'g'
	}
	text := strconv.FormatFloat(v, verb, f.precision, bits)
	if f.plus && text[0] != '-' && text[0] != '+' {
		text = "+" + text
	}
	return text
}

func (f directive) complex(v complex128, bits int) string {
	second := f
	second.plus = true
	return "(" + f.float(real(v), bits) + second.float(imag(v), bits) + "i)"
}

func (f directive) string(s string) string {
	if f.precision >= 0 && f.verb != 'x' {
		for i := range s {
			if f.precision == 0 {
				s = s[:i]
				break
			}
			f.precision--
		}
	}
	switch {
	case f.verb == 'q' && f.sharp && strconv.CanBackquote(s):
		return "`" + s + "`"
	case f.verb == 'q' && f.plus:
		return strconv.QuoteToASCII(s)
	case f.verb == 'q', f.verb == 'v' && f.sharp:
		return strconv.Quote(s)
	case f.verb == 'x':
		text := ""
		for i := range len(s) {
			if f.space && i > 0 {
				text += " "
			}
			text += directive{verb: 'x', precision: 2}.integer(uint64(s[i]), false)
		}
		return text
	}
	return s
}

func Sprintln(args ...any) string {
	text := ""
	for i, a := range args {
		if i > 0 {
			text += " "
		}
		text += directive{verb: 'v', precision: -1}.format(a)
	}
	return text + "\n"
}

// Sprint puts a space between two values if neither is a string.
func Sprint(args ...any) string {
	text := ""
	before := true
	for i, a := range args {
		_, is := a.(string)
		if i > 0 && !is && !before {
			text += " "
		}
		before = is
		text += directive{verb: 'v', precision: -1}.format(a)
	}
	return text
}

func Errorf(format string, args ...any) error { return errors.New(Sprintf(format, args...)) }

func Fprintf(w io.Writer, format string, args ...any) (int, error) {
	return w.Write([]byte(Sprintf(format, args...)))
}

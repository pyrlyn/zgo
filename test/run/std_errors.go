// stderr

// Package errors finds errors with the types that reflection reads.
package main

import "errors"

type myErr struct{ n int }

func (e *myErr) Error() string { return "my" }

type valErr string

func (e valErr) Error() string { return "val " + string(e) }

type bigErr struct {
	a, b, c int
	s       string
}

func (e bigErr) Error() string { return e.s }

type wrap struct {
	error
	msg string
}

func (w wrap) Unwrap() error { return w.error }

type timeout interface{ Timeout() bool }
type tErr struct{ bigErr }

func (tErr) Timeout() bool { return true }

type isErr struct{}

func (isErr) Error() string        { return "is" }
func (isErr) Is(target error) bool { return target == errors.ErrUnsupported }
func (isErr) As(target any) bool {
	if p, ok := target.(*valErr); ok {
		*p = "from As"
		return true
	}
	return false
}

func try(name string, f func()) {
	defer func() {
		if r := recover(); r != nil {
			if e, ok := r.(error); ok {
				println(name, "panic", e.Error())
			} else {
				println(name, "panic", r.(string))
			}
		}
	}()
	f()
}

func main() {
	a := errors.New("a")
	b := &myErr{3}
	w := wrap{b, "w"}
	println(errors.Is(w, b), errors.Is(w, a), errors.Unwrap(w) == error(b))
	var m *myErr
	println(errors.As(w, &m), m.n)
	var v valErr
	println(errors.As(wrap{valErr("x"), ""}, &v), string(v), v.Error())
	var big bigErr
	println(errors.As(errors.Join(a, wrap{bigErr{1, 2, 3, "big" + v.Error()}, ""}), &big), big.a, big.c, big.s)
	var t timeout
	println(errors.As(wrap{tErr{big}, ""}, &t), t.Timeout(), t.(error).Error())
	println(errors.As(wrap{b, ""}, &t))
	var e error
	println(errors.As(w, &e), e == error(w))
	println(errors.Is(wrap{isErr{}, ""}, errors.ErrUnsupported), errors.As(wrap{isErr{}, ""}, &v), string(v))
	j := errors.Join(a, nil, b)
	println(j.Error(), errors.Is(j, b), errors.Join(nil, nil) == nil)
	if x, ok := errors.AsType[*myErr](w); ok {
		println("AsType", x.n)
	}
	try("nil target", func() { errors.As(a, nil) })
	try("no pointer", func() { errors.As(a, 5) })
	try("nil pointer", func() { errors.As(a, (*error)(nil)) })
	try("no error", func() { var s string; errors.As(a, &s) })
	try("not comparable", func() { println(errors.Is(errors.Join(a), errors.Join(a))) })
}

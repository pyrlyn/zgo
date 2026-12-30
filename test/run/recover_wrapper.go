// unsupported: zgo has no build command yet

// A deferred method can recover, even if the call goes through a function
// that the compiler made (docs/go-ssa-audit.md).
package main

import "os"

type value struct{ name string }

func (v value) Recover() {
	result := "nothing"
	if recover() != nil {
		result = "recovered"
	}
	os.Stdout.WriteString(v.name + ": " + result + "\n")
}

type recoverer interface{ Recover() }

type byPointer struct{ *value }

type byInterface struct{ recoverer }

func try(f func()) {
	defer func() {
		if recover() != nil {
			os.Stdout.WriteString("not recovered\n")
		}
	}()
	f()
}

func main() {
	try(func() { defer value{"value"}.Recover(); panic(1) })
	try(func() { defer (&value{"pointer"}).Recover(); panic(1) })
	try(func() { f := value{"method value"}.Recover; defer f(); panic(1) })
	try(func() { f := (&value{"method value of a pointer"}).Recover; defer f(); panic(1) })
	try(func() { defer value.Recover(value{"method expression"}); panic(1) })
	try(func() { f := (*value).Recover; defer f(&value{"method expression of a pointer"}); panic(1) })
	try(func() { var r recoverer = value{"interface"}; defer r.Recover(); panic(1) })
	try(func() { var r recoverer = &value{"pointer in an interface"}; defer r.Recover(); panic(1) })
	try(func() { var r recoverer = value{"method value of an interface"}; f := r.Recover; defer f(); panic(1) })
	try(func() { defer byPointer{&value{"promoted"}}.Recover(); panic(1) })
	try(func() {
		var r recoverer = byInterface{byPointer{&value{"promoted twice, in an interface"}}}
		defer r.Recover()
		panic(1)
	})
	try(func() { defer func() { value{"called by a deferred function"}.Recover() }(); panic(1) })
}

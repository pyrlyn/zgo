// unsupported: zgo has no build command yet

// Loops over functions: a defer in the body runs when the function around the
// loop returns. go/ssa drops that if there is no other defer, and it does not
// convert the body to a named type (docs/go-ssa-audit.md).
package main

import "os"

func print(s string) { os.Stdout.WriteString(s + "\n") }

func letters(yield func(string) bool) {
	defer print("letters end")
	_ = yield("a") && yield("b") && yield("c")
}

func onlyInBody() {
	for s := range letters {
		defer print("defer " + s)
	}
	print("after the loop")
}

func early() (result string) {
	for s := range letters {
		defer func() { result += s }()
		if s == "b" {
			return "returned "
		}
	}
	return "end"
}

func recovers() (result string) {
	for s := range letters {
		defer func() {
			if r := recover(); r != nil {
				result = "recovered " + r.(string)
			}
		}()
		panic(s)
	}
	return "end"
}

type yield func(int) bool

func numbers(y yield) { _ = y(1) && y(2) }

func main() {
	onlyInBody()
	print(early())
	print(recovers())
	for i := range numbers {
		print("number " + string(rune('0'+i)))
	}
}

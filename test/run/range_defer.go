// stderr

// Loops over functions: a defer in the body runs when the function around the
// loop returns. go/ssa drops that if there is no other defer, and it does not
// convert the body to a named type (docs/go-ssa-audit.md).
package main

func letters(yield func(string) bool) {
	defer println("letters end")
	_ = yield("a") && yield("b") && yield("c")
}

func onlyInBody() {
	for s := range letters {
		defer println("defer " + s)
	}
	println("after the loop")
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
	println(early())
	println(recovers())
	for i := range numbers {
		println("number " + string(rune('0'+i)))
	}
}

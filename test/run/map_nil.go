// exit: 2
// stderr

// Only a write to a map that is nil is an error.
package main

func put(m map[string]int, key string) {
	m[key] = 1
}

func main() {
	var m map[string]int
	println(m["a"])
	put(m, "a")
}

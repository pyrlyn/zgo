// exit: 2
// stderr

// A field of a nil pointer. The deferred call runs before the end.
package main

type T struct{ a [100]int }

func f(p *T) int { return p.a[3] }
func main()      { defer println("d"); println(f(nil)) }

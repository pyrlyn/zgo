// exit: 2
// stderr

// A panic with nil is an error.
package main

func main() { defer func() { panic(nil) }(); panic(complex(1, 2)) }

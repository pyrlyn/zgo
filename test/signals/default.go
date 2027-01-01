// Asks for no signal, and lives until one ends it.
package main

import _ "unsafe"

//go:linkname ignored os/signal.signal_ignored
func ignored(s uint32) bool

//go:linkname sleep time.Sleep
func sleep(ns int64)

func main() {
	println("SIGHUP is ignored:", ignored(1))
	for {
		sleep(5_000_000)
		println("alive")
	}
}

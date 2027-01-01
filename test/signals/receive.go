// Receives all signals, and does something else after some of them.
package main

import (
	"runtime"
	_ "unsafe"
)

//go:linkname enable os/signal.signal_enable
func enable(s uint32)

//go:linkname disable os/signal.signal_disable
func disable(s uint32)

//go:linkname ignore os/signal.signal_ignore
func ignore(s uint32)

//go:linkname ignored os/signal.signal_ignored
func ignored(s uint32) bool

//go:linkname receive os/signal.signal_recv
func receive() uint32

//go:linkname waitUntilIdle os/signal.signalWaitUntilIdle
func waitUntilIdle()

// Package os calls this when a write to the standard output has failed.
//
//go:linkname sigpipe os.sigpipe
func sigpipe()

const (
	sighup  = 1
	sigint  = 2
	sigquit = 3
	sigfpe  = 8
	sigPipe = 13
	sigalrm = 14
	sigterm = 15
)

func main() {
	// Stock Go needs this before someone receives.
	for s := range uint32(65) {
		enable(s)
	}
	signals := make(chan uint32)
	go func() {
		for {
			signals <- receive()
		}
	}()
	// Another goroutine always runs.
	go func() {
		for {
			runtime.Gosched()
		}
	}()
	println("ready")
	for s := range signals {
		println("signal", s)
		switch s {
		case sigterm:
			ignore(sighup)
			println("SIGHUP is ignored:", ignored(sighup))
		case sigquit:
			disable(sigint)
			waitUntilIdle()
		case sigalrm:
			sigpipe()
		case sigfpe:
			disable(sigPipe)
			sigpipe()
		}
		println("ready")
	}
}

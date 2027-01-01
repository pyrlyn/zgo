package runtime

import _ "unsafe" // for go:linkname

// Package os/signal has the following functions without code, and sigqueue.go of stock
// Go says what they do.

//go:linkname signalRecv os/signal.signal_recv
func signalRecv() uint32 { return uint32(receiveSignal()) }

//go:linkname signalEnable os/signal.signal_enable
func signalEnable(s uint32) { enableSignal(int(s)) }

//go:linkname signalDisable os/signal.signal_disable
func signalDisable(s uint32) { disableSignal(int(s)) }

//go:linkname signalIgnore os/signal.signal_ignore
func signalIgnore(s uint32) { ignoreSignal(int(s)) }

//go:linkname signalIgnored os/signal.signal_ignored
func signalIgnored(s uint32) bool { return isSignalIgnored(int(s)) != 0 }

//go:linkname signalWaitUntilIdle os/signal.signalWaitUntilIdle
func signalWaitUntilIdle() { waitForSignals() }

// Package os calls this one after a write to a pipe that nobody reads.
//
//go:linkname sigpipe os.sigpipe
func sigpipe() { endByPipe() }

// runtime/signal.zig has the following functions.

//go:linkname receiveSignal zgo_receive_signal
func receiveSignal() int

//go:linkname enableSignal zgo_enable_signal
func enableSignal(number int)

//go:linkname disableSignal zgo_disable_signal
func disableSignal(number int)

//go:linkname ignoreSignal zgo_ignore_signal
func ignoreSignal(number int)

//go:linkname isSignalIgnored zgo_is_signal_ignored
func isSignalIgnored(number int) int

//go:linkname waitForSignals zgo_wait_for_signals
func waitForSignals()

//go:linkname endByPipe zgo_end_by_pipe
func endByPipe()

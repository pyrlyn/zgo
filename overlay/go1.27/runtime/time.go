package runtime

import "unsafe"

// Package time has the following functions without code, and its documentation says
// what they do.

// runtime/timer/queue.zig has this one.
//
//go:linkname nanotime
func nanotime() int64 { return clock() }

//go:linkname clock zgo_nanotime
func clock() int64

//go:linkname timeSleep time.Sleep
func timeSleep(ns int64) { sleep(ns) }

//go:linkname sleep zgo_sleep
func sleep(ns int64)

// A timeTimer has the fields of time.Timer and time.Ticker first.
type timeTimer struct {
	c    unsafe.Pointer // <-chan time.Time
	init bool
	// The program can change c, but the timer needs the channel.
	channel unsafe.Pointer
	timer   unsafe.Pointer
}

//go:linkname newTimer time.newTimer
func newTimer(when, period int64, f func(arg any, seq uintptr, delay int64), arg any, c unsafe.Pointer) *timeTimer {
	t := &timeTimer{init: true, channel: c, timer: makeTimer(f, &arg, c)}
	setTimer(t.timer, when, period)
	return t
}

//go:linkname stopTimer time.stopTimer
func stopTimer(t *timeTimer) bool { return clearTimer(t.timer) != 0 }

//go:linkname resetTimer time.resetTimer
func resetTimer(t *timeTimer, when, period int64) bool { return setTimer(t.timer, when, period) != 0 }

// runtime/timer/timer.zig has the following functions, and calls the last one.

//go:linkname makeTimer zgo_make_timer
func makeTimer(f func(arg any, seq uintptr, delay int64), arg *any, c unsafe.Pointer) unsafe.Pointer

//go:linkname setTimer zgo_set_timer
func setTimer(t unsafe.Pointer, when, period int64) int

//go:linkname clearTimer zgo_stop_timer
func clearTimer(t unsafe.Pointer) int

//go:linkname callTimer zgo_call_timer
func callTimer(f func(arg any, seq uintptr, delay int64), arg *any, delay int64) { f(*arg, 0, delay) }

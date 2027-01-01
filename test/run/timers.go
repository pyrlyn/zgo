// stderr

// The timers of package runtime, with the names under which package time uses them.
package main

import "unsafe"

const ms = 1000000

type timer struct {
	c    <-chan int64
	init bool
}

//go:linkname sleep time.Sleep
func sleep(ns int64)

//go:linkname nanotime runtime.nanotime
func nanotime() int64

//go:linkname newTimer time.newTimer
func newTimer(when, period int64, f func(any, uintptr, int64), arg any, c unsafe.Pointer) *timer

//go:linkname stopTimer time.stopTimer
func stopTimer(t *timer) bool

//go:linkname resetTimer time.resetTimer
func resetTimer(t *timer, when, period int64) bool

// send does what the one of package time does.
func send(c any, _ uintptr, late int64) {
	select {
	case c.(chan int64) <- nanotime() - late:
	default:
	}
}

func start(f any, _ uintptr, _ int64) { go f.(func())() }

func newChannelTimer(ns, period int64) *timer {
	c := make(chan int64, 1)
	t := newTimer(nanotime()+ns, period, send, c, *(*unsafe.Pointer)(unsafe.Pointer(&c)))
	t.c = c
	return t
}

func after(ns int64) <-chan int64 { return newChannelTimer(ns, 0).c }

func afterFunc(ns int64, f func()) *timer { return newTimer(nanotime()+ns, 0, start, f, nil) }

func reset(t *timer, ns int64) bool { return resetTimer(t, nanotime()+ns, 0) }

func isEmpty(c <-chan int64) bool {
	select {
	case <-c:
		return false
	default:
		return true
	}
}

func sleeping() {
	begin := nanotime()
	sleep(-1)
	sleep(0)
	sleep(2 * ms)
	println("slept", nanotime()-begin >= 2*ms)

	order := make(chan int, 5)
	for _, i := range []int{4, 2, 1, 3, 0} {
		go func() {
			sleep(int64(i) * 20 * ms)
			order <- i
		}()
	}
	for range 5 {
		println("sleeper", <-order)
	}
}

func channels() {
	begin := nanotime()
	at := <-after(2 * ms)
	println("after", at-begin >= 2*ms, nanotime() >= at)

	// Nothing looks at the channel until the time is over.
	t := newChannelTimer(ms, 0)
	println("room", len(t.c), cap(t.c), t.init)
	sleep(3 * ms)
	println("due", len(t.c), isEmpty(t.c), isEmpty(t.c))
	println("stop after receive", stopTimer(t), stopTimer(t))

	println("reset", reset(t, ms), reset(t, ms))
	sleep(3 * ms)
	println("stop before receive", stopTimer(t), isEmpty(t.c), stopTimer(t))

	reset(t, ms)
	sleep(3 * ms)
	// The old time is gone.
	begin = nanotime()
	println("reset before receive", reset(t, 2*ms), <-t.c-begin >= 2*ms)

	// A goroutine waits while the time changes.
	reset(t, 1000000*ms)
	done := make(chan bool)
	go func() { done <- <-t.c-begin < 1000000*ms }()
	sleep(ms)
	println("earlier", reset(t, ms), <-done)

	// Nobody waits for the channel any more.
	t = newChannelTimer(1000000*ms, 0)
	select {
	case <-t.c:
		println("too early")
	case <-after(ms):
		println("timeout")
	}
	println("stop", stopTimer(t), isEmpty(t.c))

	select {
	case <-newChannelTimer(1, 0).c:
		println("the earlier one")
	case <-after(1000000 * ms):
		println("the later one")
	}
}

func tickers() {
	begin := nanotime()
	t := newChannelTimer(ms, ms)
	last := begin
	for range 5 {
		at := <-t.c
		println("tick", at > last, (at-begin) >= ms)
		last = at
	}
	// Ticks that nobody receives are lost.
	sleep(5 * ms)
	println(isEmpty(t.c), isEmpty(t.c))
	println("stop", stopTimer(t), isEmpty(t.c), stopTimer(t))
	println("reset", resetTimer(t, nanotime()+ms, 2*ms))
	first := <-t.c
	println("in order", first < <-t.c)
	stopTimer(t)

	// One that runs for ever needs no memory when it is forgotten.
	newChannelTimer(ms, ms)
	<-newChannelTimer(ms, ms).c
}

func functions() {
	done := make(chan string)
	afterFunc(ms, func() { done <- "called" })
	println(<-done)

	t := afterFunc(1000000*ms, func() { done <- "called again" })
	println("stop", stopTimer(t), stopTimer(t))
	println("reset", reset(t, 1000000*ms), reset(t, ms))
	println(<-done)
	println("stop", stopTimer(t), t.c == nil)
	println("reset", reset(t, ms), <-done)

	calls := make(chan int)
	n := 0
	var count func(any, uintptr, int64)
	count = func(any, uintptr, int64) {
		n++
		m := n
		go func() { calls <- m }()
	}
	t = newTimer(nanotime()+ms, ms, count, nil, nil)
	sum := 0
	for range 5 {
		sum += <-calls
	}
	println("periodic", sum >= 15, stopTimer(t))
	sleep(3 * ms)
	for more := true; more; {
		select {
		case <-calls:
		default:
			more = false
		}
	}

	// These stay in the queue until the program ends.
	afterFunc(1000000*ms, func() { println("never") })
	afterFunc(1<<62, func() { println("never") })
}

func main() {
	sleeping()
	channels()
	tickers()
	functions()
}

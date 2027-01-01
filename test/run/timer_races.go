// stderr

// Stop and Reset while a timer is due: it either does what it has to, or one of them returns
// true.
package main

import "unsafe"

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

const (
	hour    = 3600 * 1000000000
	rounds  = 2000
	workers = 4
)

func send(c any, _ uintptr, _ int64) {
	select {
	case c.(chan int64) <- nanotime():
	default:
	}
}

func start(f any, _ uintptr, _ int64) { go f.(func())() }

func newChannelTimer(ns int64) *timer {
	c := make(chan int64, 1)
	t := newTimer(nanotime()+ns, 0, send, c, *(*unsafe.Pointer)(unsafe.Pointer(&c)))
	t.c = c
	return t
}

// change lets several goroutines set and stop the timer, and returns how often it was to do
// something, and how often that was prevented.
func change(t *timer) (set, prevented int) {
	results := make(chan int)
	for w := range workers {
		go func() {
			prevented := 0
			for i := range rounds {
				var was bool
				if (i+w)%3 == 0 {
					was = stopTimer(t)
				} else {
					was = resetTimer(t, nanotime()+int64(i*7919%10000), 0)
				}
				if was {
					prevented++
				}
				if i%5 == 0 {
					sleep(int64(i * 31 % 10000))
				}
			}
			results <- prevented
		}()
	}
	for w := range workers {
		for i := range rounds {
			if (i+w)%3 != 0 {
				set++
			}
		}
		prevented += <-results
	}
	if stopTimer(t) {
		prevented++
	}
	return set, prevented
}

func main() {
	calls := make(chan bool, workers*rounds)
	t := newTimer(nanotime()+hour, 0, start, func() { calls <- true }, nil)
	set, prevented := change(t)
	// The last goroutines may just have started.
	for range set + 1 - prevented {
		<-calls
	}
	sleep(1000000)
	println("functions", len(calls))

	t = newChannelTimer(hour)
	received := make(chan int)
	stop := make(chan bool)
	go func() {
		n := 0
		for {
			select {
			case <-t.c:
				n++
			case <-stop:
				received <- n
				return
			}
		}
	}()
	set, prevented = change(t)
	stop <- true
	// Both a Stop and a Reset of stock Go can say that they have prevented the same value. In
	// zgo this is always 0.
	println("values", set+1-prevented-<-received > 0)

	// No old value is there after Stop and Reset.
	old := 0
	for i := range rounds {
		t := newChannelTimer(int64(i % 20 * 100))
		if i%2 == 0 {
			stopTimer(t)
		} else {
			resetTimer(t, nanotime()+hour, 0)
		}
		select {
		case <-t.c:
			old++
		default:
		}
	}
	println("old values", old)
}

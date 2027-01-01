// Prints what timers cost, in ns. measure.sh runs it with zgo and with stock Go.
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

const hour = 3600 * 1000000000

func send(c any, _ uintptr, late int64) {
	select {
	case c.(chan int64) <- nanotime() - late:
	default:
	}
}

func start(f any, _ uintptr, _ int64) { go f.(func())() }

func channelTimer(ns, period int64) *timer {
	c := make(chan int64, 1)
	t := newTimer(nanotime()+ns, period, send, c, *(*unsafe.Pointer)(unsafe.Pointer(&c)))
	t.c = c
	return t
}

func measure(name string, n int64, f func()) {
	f()
	best := int64(1 << 62)
	for range 5 {
		begin := nanotime()
		f()
		best = min(best, nanotime()-begin)
	}
	println(name, best/n)
}

// late returns by how much n sleeps of so many ns take longer on average.
func late(ns, n int64) int64 {
	begin := nanotime()
	for range n {
		sleep(ns)
	}
	return (nanotime()-begin)/n - ns
}

func main() {
	nothing := func() {}
	measure("AfterFunc and Stop", 100_000, func() {
		for range 100_000 {
			stopTimer(newTimer(nanotime()+hour, 0, start, nothing, nil))
		}
	})
	measure("NewTimer and Stop", 100_000, func() {
		for range 100_000 {
			stopTimer(channelTimer(hour, 0))
		}
	})
	many := make([]*timer, 100_000)
	for i := range many {
		many[i] = newTimer(nanotime()+hour+int64(i)*7919%100_000, 0, start, nothing, nil)
	}
	measure("Reset one of 100,000", 100_000, func() {
		for i := range many {
			resetTimer(many[i*7919%len(many)], nanotime()+hour+int64(i), 0)
		}
	})
	for _, t := range many {
		stopTimer(t)
	}
	c := make(chan int)
	go func() {
		for i := 0; ; i++ {
			c <- i
		}
	}()
	measure("select with a timeout", 100_000, func() {
		for range 100_000 {
			t := channelTimer(hour, 0)
			select {
			case <-c:
			case <-t.c:
			}
			stopTimer(t)
		}
	})
	done := make(chan bool)
	measure("one of 1,000 goroutines sleeps for 1 us", 200_000, func() {
		for range 1000 {
			go func() {
				for range 200 {
					sleep(1000)
				}
				done <- true
			}()
		}
		for range 1000 {
			<-done
		}
	})
	println("how late a sleep of 10 us ends", late(10_000, 2000))
	println("how late a sleep of 1 ms ends", late(1_000_000, 200))
}

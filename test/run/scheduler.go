// stderr
// exit: 2

package main

import "runtime"

// The locks of init are those of the first goroutine.
func init() {
	runtime.LockOSThread()
	runtime.LockOSThread()
	runtime.UnlockOSThread()
}

// count starts goroutines and waits for them without a channel.
func count(n int) int {
	before := runtime.NumGoroutine()
	for range n {
		go func() { runtime.Gosched() }()
	}
	// There is one processor, so none of them has run yet.
	during := runtime.NumGoroutine() - before
	for runtime.NumGoroutine() > before {
		runtime.Gosched()
	}
	return during
}

// order has a turn for each goroutine, as only one can run at a time.
func order() {
	turn, ended := 0, 0
	for i := range 3 {
		go func() {
			// This one is the only one that its thread runs.
			if i == 1 {
				runtime.LockOSThread()
			}
			for range 3 {
				for turn%3 != i {
					runtime.Gosched()
				}
				println("goroutine", i)
				turn++
			}
			ended++
		}()
	}
	for ended < 3 {
		runtime.Gosched()
	}
}

func main() {
	runtime.GOMAXPROCS(3)
	println(runtime.GOMAXPROCS(5), runtime.GOMAXPROCS(0), runtime.GOMAXPROCS(-1), runtime.GOMAXPROCS(1))
	order()
	println(count(1000))
	runtime.GOMAXPROCS(5000)
	println(runtime.GOMAXPROCS(0))
	runtime.SetDefaultGOMAXPROCS()
	println(runtime.GOMAXPROCS(0) == runtime.NumCPU(), runtime.NumGoroutine())
	println(runtime.GOOS, runtime.GOARCH, runtime.Compiler, runtime.Version())

	go func() {
		runtime.LockOSThread()
		runtime.UnlockOSThread()
		runtime.UnlockOSThread()
		runtime.LockOSThread()
		select {}
	}()
	for runtime.NumGoroutine() < 2 {
		runtime.Gosched()
	}
	runtime.GOMAXPROCS(1)
	// The last call has let the other one wait.
	runtime.Gosched()
	select {}
}

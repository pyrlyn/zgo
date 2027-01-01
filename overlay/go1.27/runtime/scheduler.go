package runtime

import _ "unsafe" // for go:linkname

// GOMAXPROCS sets how many goroutines can run at the same time and returns the
// setting before. It does not change it if n < 1.
func GOMAXPROCS(n int) int { return setProcessors(n) }

// SetDefaultGOMAXPROCS sets GOMAXPROCS to what it is at the start of a program
// if the environment variable of this name is not set.
func SetDefaultGOMAXPROCS() { setProcessors(cpuCount()) }

// NumCPU returns the number of logical CPUs that the process can use.
func NumCPU() int { return cpuCount() }

// NumGoroutine returns the number of goroutines that have not ended.
func NumGoroutine() int { return goroutineCount() }

// Gosched lets other goroutines run.
func Gosched() { gosched() }

// LockOSThread ties the goroutine to its thread until UnlockOSThread was called
// as often. No other goroutine runs in this thread, and it ends with the
// goroutine.
func LockOSThread() { lockThread() }

// UnlockOSThread undoes one call of LockOSThread. Without one it does nothing.
func UnlockOSThread() { unlockThread() }

// runtime/sched/scheduler.zig and runtime/entry.zig have these.

//go:linkname setProcessors zgo_set_processors
func setProcessors(n int) int

//go:linkname cpuCount zgo_cpu_count
func cpuCount() int

//go:linkname goroutineCount zgo_goroutine_count
func goroutineCount() int

//go:linkname gosched zgo_gosched
func gosched()

//go:linkname lockThread zgo_lock_thread
func lockThread()

//go:linkname unlockThread zgo_unlock_thread
func unlockThread()

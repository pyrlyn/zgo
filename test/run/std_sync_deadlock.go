// exit: 2
// stderr

package main

import "sync"

// A goroutine waits for each of the types of package sync.
func main() {
	var m sync.Mutex
	var rw, readers sync.RWMutex
	var wg, started sync.WaitGroup
	c := sync.NewCond(new(sync.Mutex))
	m.Lock()
	rw.Lock()
	readers.RLock()
	wg.Add(1)
	start := func(f func()) {
		started.Add(1)
		go func() {
			started.Done()
			f()
		}()
	}
	start(func() { m.Lock() })
	start(func() { rw.RLock() })
	start(func() { readers.Lock() })
	start(func() { c.L.Lock(); c.Wait() })
	started.Wait()
	wg.Wait()
}

// Packages sync and sync/atomic, with goroutines that use the same values.

// processors: 4
// stderr

package main

import (
	"math"
	"runtime"
	"sync"
	"sync/atomic"
)

const goroutines, rounds = 16, 2000

// together calls f in many goroutines and waits for them.
func together(f func(i int)) {
	var wg sync.WaitGroup
	for i := range goroutines {
		wg.Go(func() { f(i) })
	}
	wg.Wait()
}

func mutex() {
	var m sync.Mutex
	var rw sync.RWMutex
	n, both := 0, [2]int{}
	together(func(i int) {
		for r := range rounds {
			m.Lock()
			n++
			if r%100 == 0 {
				runtime.Gosched()
			}
			m.Unlock()
			if (r+i)%8 == 0 {
				rw.Lock()
				both[0]++
				both[1]++
				rw.Unlock()
				continue
			}
			rw.RLock()
			if both[0] != both[1] {
				panic("somebody writes")
			}
			rw.RUnlock()
		}
	})
	println("mutex", n, both[0], both[1], m.TryLock(), m.TryLock(), rw.TryRLock(), rw.TryLock())
}

func cond() {
	c := sync.NewCond(new(sync.Mutex))
	turn, ready := 0, sync.WaitGroup{}
	ready.Add(goroutines)
	done := make(chan int, goroutines)
	for i := range goroutines {
		go func() {
			c.L.Lock()
			ready.Done()
			for turn <= i {
				c.Wait()
			}
			c.L.Unlock()
			done <- i
		}()
	}
	ready.Wait()
	sum := 0
	for range goroutines {
		c.L.Lock()
		turn++
		c.L.Unlock()
		c.Broadcast()
		sum += <-done
	}
	// A queue whose ends wait for each other.
	var queue []int
	got := 0
	go func() {
		for i := range rounds {
			c.L.Lock()
			for len(queue) == 3 {
				c.Wait()
			}
			queue = append(queue, i)
			c.L.Unlock()
			c.Signal()
		}
	}()
	for range rounds {
		c.L.Lock()
		for len(queue) == 0 {
			c.Wait()
		}
		got += queue[0]
		queue = queue[1:]
		c.L.Unlock()
		c.Signal()
	}
	println("cond", sum, got)
}

func once() {
	var o sync.Once
	n := 0
	value := sync.OnceValue(func() *int { n += 10; return new(int) })
	together(func(int) {
		o.Do(func() { n++ })
		*value() += 0
	})
	failing := sync.OnceFunc(func() { panic("once") })
	for range 2 {
		func() {
			defer func() { println("recovered", recover().(string)) }()
			failing()
		}()
	}
	first := value()
	println("once", n, first == value())
}

type node struct {
	value int
	next  *node
}

func numbers() {
	var a atomic.Int64
	var b atomic.Uint32
	var c, max int32
	var flag atomic.Bool
	together(func(i int) {
		for r := range rounds {
			a.Add(int64(i))
			b.Add(^uint32(0))
			atomic.AddInt32(&c, 1)
			for v := int32(i * r); ; {
				old := atomic.LoadInt32(&max)
				if old >= v || atomic.CompareAndSwapInt32(&max, old, v) {
					break
				}
			}
		}
		flag.Store(true)
	})
	println("numbers", a.Load(), b.Load(), c, max, flag.Load())
	u := uint32(0xf0f0)
	println(atomic.AndUint32(&u, 0xff00), atomic.OrUint32(&u, 1), atomic.SwapUint32(&u, 7), atomic.LoadUint32(&u))
	w := uint64(math.MaxUint64)
	println(atomic.AddUint64(&w, 2), atomic.CompareAndSwapUint64(&w, 2, 3), atomic.CompareAndSwapUint64(&w, 1, 3), atomic.LoadUint64(&w))
	add := atomic.AddInt32
	println(add(&c, -5))
}

func pointers() {
	// A stack of which goroutines take nodes that others have just put there.
	var top atomic.Pointer[node]
	var sum atomic.Int64
	together(func(i int) {
		for r := range rounds {
			for n := (&node{value: i + r}); ; {
				n.next = top.Load()
				if top.CompareAndSwap(n.next, n) {
					break
				}
			}
			for {
				n := top.Load()
				if top.CompareAndSwap(n, n.next) {
					sum.Add(int64(n.value))
					break
				}
			}
		}
	})
	println("stack", sum.Load(), top.Load() == nil)
	var last atomic.Pointer[node]
	together(func(i int) {
		for r := range rounds {
			if old := last.Swap(&node{value: r}); old != nil && old.value > rounds {
				panic("not a node")
			}
			if r%3 == i%3 {
				last.Store(nil)
			}
		}
	})
	last.Store(nil)

	var v atomic.Value
	println("value", v.Load() == nil, v.CompareAndSwap(nil, "first"), v.Swap("second").(string), v.Load().(string))
	together(func(i int) {
		for range rounds {
			v.Store(string(rune('a'+i)) + " and something behind it")
			if len(v.Load().(string)) != 25 {
				panic("not one of the strings")
			}
		}
	})
	func() {
		defer func() { println("recovered", recover().(string)) }()
		v.Store(1)
	}()
}

func syncMap() {
	var m sync.Map
	together(func(i int) {
		for r := range rounds {
			key := r % 64
			if old, loaded := m.LoadOrStore(key, &node{value: key}); old.(*node).value != key {
				panic("another node")
			} else if loaded && r%7 == i%7 {
				m.Delete(key)
			}
		}
	})
	m.Clear()
	for i := range 5 {
		m.Store(i, i*i)
	}
	m.Store(math.NaN(), 100)
	sum, count := 0, 0
	m.Range(func(key, value any) bool {
		if key == "new" {
			// It can be there or not.
			return true
		}
		count++
		sum += value.(int)
		if key == 3 {
			m.Delete(3)
			m.Store("new", 1000)
		}
		return true
	})
	v, loaded := m.LoadAndDelete(2)
	w, found := m.Load(3)
	println("map", count, sum, v.(int), loaded, w == nil, found)
	previous, loaded := m.Swap(4, "four")
	println(previous.(int), loaded, m.CompareAndSwap(4, 4, 5), m.CompareAndSwap(4, "four", 5), m.CompareAndDelete(4, 5))
	defer func() { println(recover().(error).Error()) }()
	m.Store([]int{1}, 1)
}

func pool() {
	made := atomic.Int32{}
	p := sync.Pool{New: func() any { made.Add(1); return new(node) }}
	together(func(i int) {
		for range rounds {
			n := p.Get().(*node)
			if n.value != 0 {
				panic("somebody has it")
			}
			n.value = i + 1
			runtime.Gosched()
			n.value = 0
			p.Put(n)
		}
	})
	println("pool", made.Load() > 0)
}

func nilPointers() {
	try := func(f func()) {
		defer func() { println(recover().(error).Error()) }()
		f()
	}
	try(func() { atomic.AddInt32(nil, 1) })
	try(func() { add := atomic.AddInt64; add(nil, 1) })
	try(func() { var p *atomic.Pointer[node]; p.Load() })
	try(func() { var p *atomic.Pointer[node]; p.Store(nil) })
	try(func() { var p *atomic.Pointer[node]; p.CompareAndSwap(nil, nil) })
}

func main() {
	mutex()
	cond()
	once()
	numbers()
	pointers()
	syncMap()
	pool()
	nilPointers()
}

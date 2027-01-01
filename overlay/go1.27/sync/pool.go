// Copyright 2013 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package sync

// A Pool is a set of temporary objects that may be individually saved and
// retrieved. The documentation of stock Go says more about it.
//
// zgo has no garbage collector that would empty it, so it keeps what it has got.
type Pool struct {
	noCopy noCopy

	// One lock for all threads is enough until a program shows that it waits for it.
	mu    Mutex
	items []any

	// New optionally specifies a function to generate
	// a value when Get would otherwise return nil.
	// It may not be changed concurrently with calls to Get.
	New func() any
}

// Put adds x to the pool.
func (p *Pool) Put(x any) {
	if x == nil {
		return
	}
	p.mu.Lock()
	p.items = append(p.items, x)
	p.mu.Unlock()
}

// Get selects an arbitrary item from the [Pool], removes it from the
// Pool, and returns it to the caller. If there is none, it returns the result of
// p.New, or nil without such a function.
func (p *Pool) Get() any {
	p.mu.Lock()
	if last := len(p.items) - 1; last >= 0 {
		x := p.items[last]
		p.items[last] = nil
		p.items = p.items[:last]
		p.mu.Unlock()
		return x
	}
	p.mu.Unlock()
	if p.New != nil {
		return p.New()
	}
	return nil
}

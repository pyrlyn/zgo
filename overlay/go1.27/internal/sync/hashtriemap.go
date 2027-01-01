// Copyright 2024 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package sync

// HashTrieMap is a map that several goroutines can use at the same time. The zero value is
// empty and ready to use. It must not be copied after first use.
//
// The one of stock Go is a tree whose nodes refer to their parents. Without a garbage
// collector, such a cycle is never freed, and reading a node would change its count. So this
// is a map with a lock.
type HashTrieMap[K comparable, V any] struct {
	mu Mutex
	m  map[K]V
}

// Load returns the value stored in the map for a key, or nil if no
// value is present.
// The ok result indicates whether value was found in the map.
func (ht *HashTrieMap[K, V]) Load(key K) (value V, ok bool) {
	// A key that is an interface can have a type that cannot be one. That panics.
	ht.mu.Lock()
	defer ht.mu.Unlock()
	value, ok = ht.m[key]
	return
}

// LoadOrStore returns the existing value for the key if present.
// Otherwise, it stores and returns the given value.
// The loaded result is true if the value was loaded, false if stored.
func (ht *HashTrieMap[K, V]) LoadOrStore(key K, value V) (result V, loaded bool) {
	ht.mu.Lock()
	defer ht.mu.Unlock()
	if result, loaded = ht.m[key]; loaded {
		return
	}
	ht.set(key, value)
	return value, false
}

// Store sets the value for a key.
func (ht *HashTrieMap[K, V]) Store(key K, new V) {
	_, _ = ht.Swap(key, new)
}

// Swap swaps the value for a key and returns the previous value if any.
// The loaded result reports whether the key was present.
func (ht *HashTrieMap[K, V]) Swap(key K, new V) (previous V, loaded bool) {
	ht.mu.Lock()
	defer ht.mu.Unlock()
	previous, loaded = ht.m[key]
	ht.set(key, new)
	return
}

// set needs the lock.
func (ht *HashTrieMap[K, V]) set(key K, value V) {
	if ht.m == nil {
		ht.m = make(map[K]V)
	}
	ht.m[key] = value
}

// CompareAndSwap swaps the old and new values for key
// if the value stored in the map is equal to old.
// The value type must be comparable, otherwise this CompareAndSwap will panic.
func (ht *HashTrieMap[K, V]) CompareAndSwap(key K, old, new V) (swapped bool) {
	ht.mu.Lock()
	defer ht.mu.Unlock()
	if value, ok := ht.m[key]; !ok || any(value) != any(old) {
		return false
	}
	ht.m[key] = new
	return true
}

// LoadAndDelete deletes the value for a key, returning the previous value if any.
// The loaded result reports whether the key was present.
func (ht *HashTrieMap[K, V]) LoadAndDelete(key K) (value V, loaded bool) {
	ht.mu.Lock()
	defer ht.mu.Unlock()
	value, loaded = ht.m[key]
	delete(ht.m, key)
	return
}

// Delete deletes the value for a key.
func (ht *HashTrieMap[K, V]) Delete(key K) {
	_, _ = ht.LoadAndDelete(key)
}

// CompareAndDelete deletes the entry for key if its value is equal to old.
// The value type must be comparable, otherwise this CompareAndDelete will panic.
//
// If there is no current value for key in the map, CompareAndDelete returns false
// (even if the old value is the nil interface value).
func (ht *HashTrieMap[K, V]) CompareAndDelete(key K, old V) (deleted bool) {
	ht.mu.Lock()
	defer ht.mu.Unlock()
	if value, ok := ht.m[key]; !ok || any(value) != any(old) {
		return false
	}
	delete(ht.m, key)
	return true
}

// All returns an iterator over each key and value present in the map.
//
// The iterator does not necessarily correspond to any consistent snapshot of the
// HashTrieMap's contents: no key will be visited more than once, but if the value
// for any key is stored or deleted concurrently (including by yield), the iterator
// may reflect any mapping for that key from any point during iteration. The iterator
// does not block other methods on the receiver; even yield itself may call any
// method on the HashTrieMap.
func (ht *HashTrieMap[K, V]) All() func(yield func(K, V) bool) {
	return func(yield func(key K, value V) bool) {
		ht.Range(yield)
	}
}

// Range calls f sequentially for each key and value present in the map.
// If f returns false, range stops the iteration.
//
// This exists for compatibility with sync.Map; All should be preferred.
// It provides the same guarantees as sync.Map, and All.
func (ht *HashTrieMap[K, V]) Range(yield func(K, V) bool) {
	type entry struct {
		key   K
		value V
	}
	ht.mu.Lock()
	all := make([]entry, 0, len(ht.m))
	for key, value := range ht.m {
		all = append(all, entry{key, value})
	}
	ht.mu.Unlock()
	for _, e := range all {
		// yield can have changed it. No map finds a key that is not equal to itself, such as NaN.
		value, ok := ht.Load(e.key)
		if !ok {
			key := e.key
			if key == e.key {
				continue
			}
			value = e.value
		}
		if !yield(e.key, value) {
			return
		}
	}
}

// Clear deletes all the entries, resulting in an empty HashTrieMap.
func (ht *HashTrieMap[K, V]) Clear() {
	ht.mu.Lock()
	old := ht.m
	ht.m = nil
	ht.mu.Unlock()
	// What the values refer to is released without the lock.
	clear(old)
}

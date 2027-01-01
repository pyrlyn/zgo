// exit: 2
// stderr

package main

import "sync"

func main() {
	// Nothing recovers from it.
	defer func() { println(recover() != nil) }()
	var m sync.Mutex
	m.Unlock()
}

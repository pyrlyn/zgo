// stderr

// `runtime.Goexit` runs the deferred calls. `recover` does not see it, and a panic that
// comes after it does not stop it.
package main

import "runtime"

func main() {
	done := make(chan bool)
	go func() {
		defer close(done)
		defer func() { println("goexit", recover() == nil) }()
		defer func() { defer func() { println(recover().(string)) }(); panic("in goexit") }()
		runtime.Goexit()
		println("not here")
	}()
	<-done
	done = make(chan bool)
	go func() {
		defer close(done)
		func() {
			defer func() { println("recovered", recover().(string)) }()
			defer func() { panic("after goexit") }()
			runtime.Goexit()
		}()
		println("not here")
	}()
	<-done
	done = make(chan bool)
	go func() {
		defer close(done)
		defer func() { println("goexit in panic", recover() == nil) }()
		defer runtime.Goexit()
		panic("gone")
	}()
	<-done
}

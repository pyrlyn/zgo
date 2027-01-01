// stderr

// Values that go through channels, in the order that Go defines.
package main

import "runtime"

type node struct {
	name string
	next *node
}

type large struct {
	numbers [20]int
	name    string
	node    *node
}

func main() {
	buffered()
	unbuffered()
	closed()
	kinds()
	elements()
	dropped()
	sieve()
	producers()
}

func buffered() {
	c := make(chan *node, 3)
	println(len(c), cap(c))
	// The places are used again.
	for round := range 4 {
		c <- &node{name: "first"}
		c <- &node{name: "second", next: &node{name: "behind it"}}
		println(round, len(c), (<-c).name, (<-c).next.name, len(c))
	}

	// The one that waits for room is behind those that are there.
	done := make(chan bool)
	go func() {
		for i := range 10 {
			c <- &node{name: string(rune('a' + i))}
		}
		done <- true
	}()
	for len(c) < 3 {
		runtime.Gosched()
	}
	for range 10 {
		print((<-c).name, " ")
	}
	println(<-done)
}

func unbuffered() {
	c := make(chan string)
	println(len(c), cap(c))
	go func() {
		for _, s := range []string{"one", "two", "three"} {
			c <- s + "!"
		}
		close(c)
	}()
	for s := range c {
		println(s)
	}

	// Each waits for the one before it.
	first := make(chan int)
	last := first
	for range 100 {
		next := make(chan int)
		go func(from <-chan int, to chan<- int) { to <- 1 + <-from }(last, next)
		last = next
	}
	first <- 5
	println(<-last)
}

func closed() {
	c := make(chan *node, 2)
	c <- &node{name: "left"}
	c <- nil
	close(c)
	n, ok := <-c
	println(n.name, ok, len(c))
	n, ok = <-c
	println(n == nil, ok)
	n, ok = <-c
	println(n == nil, ok)
	println(<-c == nil, len(c), cap(c))

	// All that wait find out.
	start := make(chan struct{})
	ended := make(chan int, 5)
	for range 5 {
		go func() {
			_, ok := <-start
			if !ok {
				ended <- 1
			}
		}()
	}
	for range 100 {
		runtime.Gosched()
	}
	close(start)
	sum := 0
	for range 5 {
		sum += <-ended
	}
	println(sum)
}

func kinds() {
	var nothing chan int
	println(nothing == nil, len(nothing), cap(nothing))
	c := make(chan int, 1)
	var in chan<- int = c
	var out <-chan int = c
	in <- 7
	println(out == c, len(in), cap(out), <-out)

	// Channels are values like others.
	channels := make(chan chan int, 2)
	channels <- c
	channels <- nil
	var x, y any = c, out
	println(<-channels == c, <-channels == nil, x == any(c), x == y)
	type named chan string
	n := make(named, 1)
	n <- "named"
	println(<-n)
}

func elements() {
	l := make(chan large, 2)
	for i := range 3 {
		v := large{name: "large", node: &node{name: "in it"}}
		v.numbers[19] = i
		l <- v
		v = <-l
		println(v.numbers[19], v.name, v.node.name)
	}
	empty := make(chan struct{}, 3)
	empty <- struct{}{}
	empty <- struct{}{}
	<-empty
	println(len(empty), cap(empty))
	values := make(chan any, 3)
	values <- 1
	values <- "text"
	values <- []int{1, 2, 3}
	println((<-values).(int), (<-values).(string), len((<-values).([]int)))
	bytes := make(chan byte, 300)
	for i := range 300 {
		bytes <- byte(i)
	}
	sum := 0
	for range 300 {
		sum += int(<-bytes)
	}
	println(sum)
	functions := make(chan func() int)
	go func() {
		n := 40
		functions <- func() int { n++; return n }
	}()
	f := <-functions
	f()
	println(f())
}

// What nobody receives goes with the channel. The leak check counts.
func dropped() {
	c := make(chan *node, 4)
	shared := &node{name: "shared"}
	c <- shared
	c <- shared
	<-c
	c <- &node{name: "a", next: &node{name: "b"}}
	c <- &node{name: "c", next: shared}
	c = make(chan *node, 1)
	c <- shared
	println(shared.name)
}

func sieve() {
	c := make(chan int)
	go func() {
		for i := 2; i < 60; i++ {
			c <- i
		}
		close(c)
	}()
	var from <-chan int = c
	for {
		prime, ok := <-from
		if !ok {
			break
		}
		print(prime, " ")
		to := make(chan int)
		go func(from <-chan int) {
			for i := range from {
				if i%prime != 0 {
					to <- i
				}
			}
			close(to)
		}(from)
		from = to
	}
	println()
}

// Several goroutines on both sides.
func producers() {
	for _, size := range []int{0, 1, 10} {
		c := make(chan *node, size)
		sent := make(chan bool)
		sums := make(chan int)
		for range 8 {
			go func() {
				for i := range 1000 {
					c <- &node{name: "abcdefgh"[:i%8], next: &node{}}
				}
				sent <- true
			}()
			go func() {
				sum := 0
				for n := range c {
					sum += len(n.name) + len(n.next.name)
				}
				sums <- sum
			}()
		}
		for range 8 {
			<-sent
		}
		close(c)
		sum := 0
		for range 8 {
			sum += <-sums
		}
		println(size, sum)
	}
}

// processors: 8
// stderr

// `select` with values, references, closed and nil channels, and several goroutines.
package main

type node struct {
	value int
	next  *node
}

type large struct {
	name  string
	parts [5]*node
}

func ready(a, b chan int, s chan string) {
	select {
	case x := <-a:
		println("a", x)
	case x, ok := <-b:
		println("b", x, ok)
	case s <- "sent":
		println("s")
	default:
		println("none")
	}
}

func noWait() {
	a, b, s := make(chan int, 1), make(chan int), make(chan string, 1)
	a <- 1
	s <- "full"
	ready(a, b, s)
	ready(a, b, s)
	println(<-s)
	ready(a, b, s)
	println(<-s)
	s <- "full"
	close(b)
	ready(a, b, s)
	ready(nil, nil, nil)
	select {
	default:
		println("only default")
	}
	select {
	case x := <-b:
		println("one case", x)
	}
}

// Cases that are not chosen keep their values, and the one that is gives a reference away.
func values() {
	to, other, from := make(chan *node, 1), make(chan *node), make(chan large, 2)
	n := &node{1, &node{2, nil}}
	for i := range 4 {
		select {
		case to <- n:
			println("sent", i)
		case other <- &node{3, n}:
			println("impossible")
		case l := <-from:
			println("received", l.name, l.parts[4].next.value)
		}
		if i == 0 {
			from <- large{"one" + string(rune('0'+i)), [5]*node{4: n}}
		}
		if i == 1 {
			println((<-to).next.value)
		}
		if i == 2 {
			from <- large{"two", [5]*node{4: {5, n}}}
		}
	}
	println(n.value, n.next.value, len(to), len(from))
}

// The same channel can be in several cases.
func same() {
	c := make(chan int)
	done := make(chan int)
	go func() {
		sum := 0
		for range 100 {
			select {
			case x := <-c:
				sum += x
			case x := <-c:
				sum += x
			}
		}
		done <- sum
	}()
	for i := range 100 {
		select {
		case c <- i:
		case c <- i:
		}
	}
	println("sum", <-done)
}

func sender(c chan *node, from int, done chan bool) {
	for i := range 1000 {
		c <- &node{value: from + i}
	}
	done <- true
}

func merge() {
	a, b, done := make(chan *node), make(chan *node, 3), make(chan bool)
	go sender(a, 0, done)
	go sender(b, 1000, done)
	sum, count, ended := 0, 0, 0
	for ended < 2 || count < 2000 {
		select {
		case n := <-a:
			sum += n.value
			count++
		case n := <-b:
			sum += n.value
			count++
		case <-done:
			ended++
		}
	}
	println("merged", count, sum)
}

// Two goroutines that use both channels, in opposite orders and both directions.
func opposite() {
	a, b, sums := make(chan *node), make(chan *node), make(chan int)
	const count = 5000
	work := func(x, y chan *node, seed int) {
		sum, sent, got := 0, 0, 0
		for sent < count || got < count {
			out, in := x, y
			if sent == count {
				out = nil
			}
			if got == count {
				in = nil
			}
			select {
			case out <- &node{value: seed + sent}:
				sent++
			case n := <-in:
				sum += n.value
				got++
			}
		}
		sums <- sum
	}
	go work(a, b, 0)
	go work(b, a, 7)
	go work(a, b, 11)
	go work(b, a, 13)
	println("opposite", <-sums+<-sums+<-sums+<-sums)
}

func closing() {
	quit, never, nothing, done := make(chan bool), make(chan *node), make(chan *node), make(chan int)
	for i := range 5 {
		go func() {
			n := &node{value: i}
			select {
			case never <- n:
				println("impossible")
			case _, ok := <-quit:
				if !ok {
					done <- n.value
				}
			case <-nothing:
				println("impossible")
			}
		}()
	}
	close(quit)
	sum := 0
	for range 5 {
		sum += <-done
	}
	println("closed", sum)
}

// No case that is ready has to wait for too long.
func fair() {
	var cs [4]chan int
	for i := range cs {
		cs[i] = make(chan int, 1)
		cs[i] <- i
	}
	var counts [4]int
	const rounds = 40000
	for range rounds {
		var x int
		select {
		case x = <-cs[0]:
		case x = <-cs[1]:
		case x = <-cs[2]:
		case x = <-cs[3]:
		}
		counts[x]++
		cs[x] <- x
	}
	for _, n := range counts {
		// The standard deviation is 87.
		println(n > rounds/4-700 && n < rounds/4+700)
	}
}

func main() {
	noWait()
	values()
	same()
	merge()
	opposite()
	closing()
	fair()
}

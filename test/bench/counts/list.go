// Reads, reverses and filters a linked list.
package main

type node struct {
	value int
	next  *node
}

func build(n int) *node {
	var head *node
	for i := range n {
		head = &node{i, head}
	}
	return head
}

func (n *node) sum() int {
	sum := 0
	for ; n != nil; n = n.next {
		sum += n.value
	}
	return sum
}

func reverse(head *node) *node {
	var done *node
	for head != nil {
		next := head.next
		head.next = done
		done = head
		head = next
	}
	return done
}

func filter(head *node) *node {
	for p := &head; *p != nil; {
		if (*p).value%3 == 0 {
			*p = (*p).next
		} else {
			p = &(*p).next
		}
	}
	return head
}

func main() {
	list := build(1000)
	sum := 0
	for range 10 {
		list = reverse(list)
		sum += list.sum()
	}
	println(sum, filter(list).sum())
}

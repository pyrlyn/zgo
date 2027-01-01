// Makes binary trees and counts their nodes.
package main

type node struct{ left, right *node }

func grow(depth int) *node {
	if depth == 0 {
		return &node{}
	}
	return &node{grow(depth - 1), grow(depth - 1)}
}

func (n *node) count() int {
	if n.left == nil {
		return 1
	}
	return 1 + n.left.count() + n.right.count()
}

func main() {
	long := grow(10)
	sum := 0
	for range 20 {
		sum += grow(8).count()
	}
	println(sum, long.count())
}

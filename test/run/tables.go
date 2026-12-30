// stderr

// Package-level variables with values that are known at compile time, among
// others that are not.
package main

type point struct{ x, y int }

type node struct {
	name string
	next *node
	list []point
}

var big = [40]int{3: 1, 39: 7}
var floats = [...]float64{1.5, -0.0, 2.25}
var points = []point{{1, 2}, {3, 4}}
var nodes = [...]node{{"a", nil, points[:1]}, {"b", &last, []point{{5, 6}}}}
var last = node{name: "last", list: []point{{7, 8}, {9, 10}}}
var pick = big[39]
var sub = points[1:]
var matrix = [3][20]byte{{1, 2, 3}, {4}, {5, 19: 6}}
var flag, half, c = true, float32(0.5), 1 + 2i

// change can use the variables before it, and those behind it only have a
// value afterwards.
var before = [3]int{1, 2, 3}
var changed = change()
var after = before
var pointer = &before[2]

func change() int {
	before[1] += 40
	nodes[1].next.name += "!"
	return before[1] + len(last.name)
}

func main() {
	println(big[3], big[39], floats[2], points[1].y, nodes[1].next.list[1].y, pick, sub[0].x, matrix[2][19], flag, half, c)
	println(nodes[1].name, len(nodes[0].list), cap(sub), nodes[1].list[0].x, last.name)
	println(changed, after[1], *pointer)
	*pointer = 5
	points[1].x = 6
	println(before[2], after[2], sub[0].x, nodes[0].list[0].y)
}

package main

import "init_order/first"

var d = trace("d", 3)

var y = trace("y", first.Value)

var table = [3]struct {
	name  string
	value int
}{{"zero", 0}, {"one", x}, {"two", 2}}

var number = 7

var pointer = &number

var structure = struct {
	values []int
	next   *int
}{[]int{4, 5, 6}, pointer}

func init() { println("more.go: init", number, *structure.next, table[1].value) }

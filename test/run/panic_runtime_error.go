// exit: 2
// stderr

// A failed type assertion after a nil function that is deferred.
package main

func f()    { var f func(); defer f() }
func main() { defer func() { println(recover().(error).Error()); var x any = "s"; _ = x.(int) }(); f() }

// stderr

// Functions of package runtime find the calls of a goroutine, also those that LLVM has
// inlined, and those that a panic has ended. What the runtime itself calls is not printed.
package main

import (
	"runtime"
	"strings"
)

func show(what string, skip int) {
	println(what)
	var pcs [30]uintptr
	frames := runtime.CallersFrames(pcs[:runtime.Callers(skip, pcs[:])])
	for {
		f, more := frames.Next()
		if !strings.HasPrefix(f.Function, "runtime.") {
			println("\t"+f.Function, f.File[strings.LastIndexByte(f.File, '/')+1:], f.Line, f.Entry != 0)
			if f.Func != nil && f.Func.Name() != f.Function {
				println("\tbut", f.Func.Name())
			}
		}
		if !more {
			println("\tthe last one is", f.Function)
			return
		}
	}
}

type list struct{ items []int }

func (l *list) item(i int) int { return l.items[i] }

func get[E any](s []E, i int) E {
	defer func() {
		show("deferred call", 0)
		println(recover().(error).Error())
		show("recovered", 1)
	}()
	return s[i]
}

func exit(done chan bool) {
	defer func() {
		show("goexit", 1)
		close(done)
	}()
	runtime.Goexit()
}

func twice() {
	defer func() { println(recover().(string)) }()
	defer func() {
		defer show("panic in a deferred call", 1)
		panic("second")
	}()
	panic("first")
}

func caller(skip int) {
	pc, file, line, ok := runtime.Caller(skip)
	f := runtime.FuncForPC(pc)
	if !ok || f == nil {
		println("caller", skip, ok, pc, file, line, f == nil, f.Name() == "")
		return
	}
	sameFile, sameLine := f.FileLine(pc)
	println("caller", skip, f.Name(), line, file == sameFile, line == sameLine)
}

func main() {
	show("main", 0)
	func() { show("closure", 2) }()
	get([]int{1}, 3)
	get([]string{"a"}, 1)
	done := make(chan bool)
	go exit(done)
	<-done
	twice()
	func() {
		defer func() {
			recover()
			show("method", 1)
		}()
		(&list{}).item(1)
	}()
	caller(0)
	caller(1)
	caller(20)

	println(runtime.Callers(0, nil), runtime.Callers(50, make([]uintptr, 2)))
	frame, more := runtime.CallersFrames(nil).Next()
	println(frame.PC, frame.Function, frame.Func == nil, more)
	frame, more = runtime.CallersFrames([]uintptr{0, 1 << 40}).Next()
	println(frame.PC, frame.Function, frame.Func == nil, more)
}

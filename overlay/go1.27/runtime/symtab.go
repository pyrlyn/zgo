// Copyright 2014 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package runtime

import _ "unsafe" // for go:linkname

// Caller returns the place of a call of the goroutine. That of Caller itself has the number 0.
func Caller(skip int) (pc uintptr, file string, line int, ok bool) {
	var pcs [1]uintptr
	if callers(skip+1, &pcs[0], 1) == 0 {
		return
	}
	frame, _ := CallersFrames(pcs[:]).Next()
	return frame.PC, frame.File, frame.Line, frame.PC != 0
}

// Callers writes numbers of the calls of the goroutine to pc, and returns how many. That of
// the function that has called Callers comes after the first one. Only CallersFrames and
// FuncForPC know what the numbers mean.
func Callers(skip int, pc []uintptr) int {
	if len(pc) == 0 {
		return 0
	}
	return callers(skip, &pc[0], len(pc))
}

// Frames has the calls of a stack.
type Frames struct {
	callers []uintptr
}

// A Frame is a call.
type Frame struct {
	PC uintptr
	// Func is nil if the call is inlined.
	Func     *Func
	Function string
	File     string
	Line     int
	// Entry is where the code starts that has the call.
	Entry uintptr
}

// CallersFrames returns the calls with the numbers, which are from Callers.
func CallersFrames(callers []uintptr) *Frames { return &Frames{callers} }

// Next returns a call, and whether there are more.
func (ci *Frames) Next() (frame Frame, more bool) {
	var c call
	if !ci.find(&c) {
		return
	}
	frame = Frame{PC: instruction(ci.callers[0]), Function: c.function, File: c.file, Line: c.line, Entry: c.entry}
	if !c.isInlined {
		frame.Func = &Func{c}
	}
	ci.callers = ci.callers[1:]
	return frame, ci.find(&c)
}

// find drops what is no call, up to the first one.
func (ci *Frames) find(c *call) bool {
	for ; len(ci.callers) > 0; ci.callers = ci.callers[1:] {
		if findCall(instruction(ci.callers[0]), c) != 0 {
			return true
		}
	}
	return false
}

// instruction returns an address in the instruction of a call, and not the one after it, which
// can be in another function. Small numbers are calls of stock Go that zgo does not have.
func instruction(pc uintptr) uintptr {
	if pc < 16 {
		return pc
	}
	return pc - 1
}

// A Func is a function of the program.
type Func struct {
	call call
}

// FuncForPC returns the function that has the address, or nil. zgo only knows functions with calls.
func FuncForPC(pc uintptr) *Func {
	f := new(Func)
	if findCall(pc, &f.call) == 0 && findCall(instruction(pc), &f.call) == 0 {
		return nil
	}
	return f
}

// Name returns the name of the function.
func (f *Func) Name() string {
	if f == nil {
		return ""
	}
	return f.call.function
}

// Entry returns where the code of the function starts.
func (f *Func) Entry() uintptr { return f.call.entry }

// FileLine returns the place of the call at the address or before it.
func (f *Func) FileLine(pc uintptr) (file string, line int) {
	if f.call.isInlined {
		return f.call.file, f.call.line
	}
	var c call
	for findCall(pc, &c) != 0 && c.entry == f.call.entry {
		if !c.isInlined {
			return c.file, c.line
		}
		// The call of this one.
		pc += 1 << 48
	}
	return "?", 0
}

// runtime/trace.zig has the following type and functions.

type call struct {
	function, file string
	line           int
	entry          uintptr
	isInlined      bool
}

//go:linkname callers zgo_callers
//go:noescape
func callers(skip int, pcs *uintptr, n int) int

//go:linkname findCall zgo_find_call
//go:noescape
func findCall(pc uintptr, to *call) int32

// Copyright 2009 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package runtime

import "unsafe"

// The functions without code do not exist yet. A program that calls one cannot be
// linked, and the error has its name. Methods need code, as the descriptors of their
// types refer to them. The documentation of stock Go says what all of them do.

func Breakpoint()
func CPUProfile() []byte
func GC()
func GOROOT() string
func Goexit()
func NumCgoCall() int64
func SetCPUProfileRate(hz int)
func SetCgoTraceback(version int, traceback, context, symbolizer unsafe.Pointer)
func SetFinalizer(obj any, finalizer any)
func Stack(buf []byte, all bool) int

func ReadTrace() (buf []byte)
func StartTrace() error
func StopTrace()

// A Cleanup is a function that is called when an object is gone.
type Cleanup struct {
	_ unsafe.Pointer
}

func AddCleanup[T, S any](ptr *T, cleanup func(S), arg S) Cleanup {
	addCleanup()
	return Cleanup{}
}

func addCleanup()

func (c Cleanup) Stop() {
	// No Cleanup can have a function yet.
}

// A TypeAssertionError says why a value does not have a type.
type TypeAssertionError struct {
	missingMethod string
}

// Error is for a value that the runtime has not made, as it makes none yet.
func (e *TypeAssertionError) Error() string { return "interface conversion" }
func (*TypeAssertionError) RuntimeError() {
	// It only marks the type.
}

// Calls and functions.

func Caller(skip int) (pc uintptr, file string, line int, ok bool)
func Callers(skip int, pc []uintptr) int

// Frames has the calls of a stack. There are none yet but the zero value.
type Frames struct {
	_ []uintptr
}

// A Frame is a call.
type Frame struct {
	PC       uintptr
	Func     *Func
	Function string
	File     string
	Line     int
	Entry    uintptr
}

func CallersFrames(callers []uintptr) *Frames
func (ci *Frames) Next() (frame Frame, more bool) { return }

// A Func is a function of the program. There are none yet but nil.
type Func struct {
	opaque struct{}
}

func FuncForPC(pc uintptr) *Func
func (f *Func) Entry() uintptr                              { return 0 }
func (f *Func) FileLine(pc uintptr) (file string, line int) { return }
func (f *Func) Name() string                                { return "" }

// Memory and profiles.

var MemProfileRate int = 512 * 1024

// MemStats has numbers about the memory of a program.
type MemStats struct {
	Alloc         uint64
	TotalAlloc    uint64
	Sys           uint64
	Lookups       uint64
	Mallocs       uint64
	Frees         uint64
	HeapAlloc     uint64
	HeapSys       uint64
	HeapIdle      uint64
	HeapInuse     uint64
	HeapReleased  uint64
	HeapObjects   uint64
	StackInuse    uint64
	StackSys      uint64
	MSpanInuse    uint64
	MSpanSys      uint64
	MCacheInuse   uint64
	MCacheSys     uint64
	BuckHashSys   uint64
	GCSys         uint64
	OtherSys      uint64
	NextGC        uint64
	LastGC        uint64
	PauseTotalNs  uint64
	PauseNs       [256]uint64
	PauseEnd      [256]uint64
	NumGC         uint32
	NumForcedGC   uint32
	GCCPUFraction float64
	EnableGC      bool
	DebugGC       bool
	BySize        [61]struct {
		Size    uint32
		Mallocs uint64
		Frees   uint64
	}
}

func ReadMemStats(m *MemStats)

// A StackRecord has the calls of a stack.
type StackRecord struct {
	Stack0 [32]uintptr
}

// Stack returns the calls, which end at the first 0.
func (r *StackRecord) Stack() []uintptr { return untilZero(r.Stack0[:]) }

func untilZero(stack []uintptr) []uintptr {
	for i, pc := range stack {
		if pc == 0 {
			return stack[:i]
		}
	}
	return stack
}

// A MemProfileRecord describes the objects that one place has made.
type MemProfileRecord struct {
	AllocBytes, FreeBytes     int64
	AllocObjects, FreeObjects int64
	Stack0                    [32]uintptr
}

// InUseBytes returns how many bytes are allocated and not freed.
func (r *MemProfileRecord) InUseBytes() int64 { return r.AllocBytes - r.FreeBytes }

// InUseObjects returns how many objects are allocated and not freed.
func (r *MemProfileRecord) InUseObjects() int64 { return r.AllocObjects - r.FreeObjects }

// Stack returns the calls, which end at the first 0.
func (r *MemProfileRecord) Stack() []uintptr { return untilZero(r.Stack0[:]) }

// A BlockProfileRecord describes how long goroutines have waited in one place.
type BlockProfileRecord struct {
	Count  int64
	Cycles int64
	StackRecord
}

func BlockProfile(p []BlockProfileRecord) (n int, ok bool)
func GoroutineProfile(p []StackRecord) (n int, ok bool)
func MemProfile(p []MemProfileRecord, inuseZero bool) (n int, ok bool)
func MutexProfile(p []BlockProfileRecord) (n int, ok bool)
func SetBlockProfileRate(rate int)
func SetMutexProfileFraction(rate int) int
func ThreadCreateProfile(p []StackRecord) (n int, ok bool)

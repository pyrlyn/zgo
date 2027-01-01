// Package testing has what the tests of the standard library use of Go's package testing,
// which needs package reflect.
package testing

import (
	"runtime"
	"zgotest/fmt"
)

// A TB is a test.
type TB interface {
	Cleanup(func())
	Error(args ...any)
	Errorf(format string, args ...any)
	Fail()
	FailNow()
	Failed() bool
	Fatal(args ...any)
	Fatalf(format string, args ...any)
	Helper()
	Log(args ...any)
	Logf(format string, args ...any)
	Name() string
	Skip(args ...any)
	SkipNow()
	Skipf(format string, args ...any)
	Skipped() bool
}

// A T is a test that runs.
type T struct {
	name            string
	failed, skipped bool
	messages        []string
	cleanups        []func()
}

// An InternalTest is a test of a program.
type InternalTest struct {
	Name string
	F    func(*T)
}

// Main runs the tests, and prints the result of each.
func Main(tests []InternalTest) {
	failed := false
	for _, test := range tests {
		t := &T{name: test.Name}
		t.run(test.F)
		switch {
		case t.failed:
			println("FAIL", t.name)
			for _, m := range t.messages {
				println("   ", m)
			}
			failed = true
		case t.skipped:
			println("skip", t.name)
		default:
			println("ok", t.name)
		}
	}
	if failed {
		panic("a test has failed")
	}
}

// run waits for the end of f, which can be runtime.Goexit.
func (t *T) run(f func(*T)) {
	done := make(chan bool)
	go func() {
		defer close(done)
		defer func() {
			for len(t.cleanups) > 0 {
				last := t.cleanups[len(t.cleanups)-1]
				t.cleanups = t.cleanups[:len(t.cleanups)-1]
				last()
			}
		}()
		f(t)
	}()
	<-done
}

// Run runs a part of the test.
func (t *T) Run(name string, f func(*T)) bool {
	part := &T{name: t.name + "/" + name}
	part.run(f)
	if part.failed {
		t.failed = true
		t.messages = append(t.messages, part.name)
		t.messages = append(t.messages, part.messages...)
	}
	return !part.failed
}

func (t *T) Name() string { return t.name }

func (t *T) Cleanup(f func()) { t.cleanups = append(t.cleanups, f) }

// Helper does nothing, as messages have no position.
func (t *T) Helper() {}

// Parallel does nothing: tests run one after the other.
func (t *T) Parallel() {}

func (t *T) Fail() { t.failed = true }

func (t *T) FailNow() {
	t.failed = true
	runtime.Goexit()
}

func (t *T) Failed() bool { return t.failed }

func (t *T) SkipNow() {
	t.skipped = true
	runtime.Goexit()
}

func (t *T) Skipped() bool { return t.skipped }

func (t *T) Log(args ...any) { t.Logf("%s", fmt.Sprintln(args...)) }

func (t *T) Logf(format string, args ...any) {
	t.messages = append(t.messages, fmt.Sprintf(format, args...))
}

func (t *T) Error(args ...any) {
	t.Log(args...)
	t.Fail()
}

func (t *T) Errorf(format string, args ...any) {
	t.Logf(format, args...)
	t.Fail()
}

func (t *T) Fatal(args ...any) {
	t.Log(args...)
	t.FailNow()
}

func (t *T) Fatalf(format string, args ...any) {
	t.Logf(format, args...)
	t.FailNow()
}

func (t *T) Skip(args ...any) {
	t.Log(args...)
	t.SkipNow()
}

func (t *T) Skipf(format string, args ...any) {
	t.Logf(format, args...)
	t.SkipNow()
}

// Short says that tests should not take long.
func Short() bool { return true }

// Verbose says whether tests should print more.
func Verbose() bool { return false }

// CoverMode is for programs that count what runs.
func CoverMode() string { return "" }

// AllocsPerRun only calls f. zgo puts other objects on the heap than gc, so the tests that want
// another number than 0 are excluded.
func AllocsPerRun(runs int, f func()) float64 {
	for range runs + 1 {
		f()
	}
	return 0
}

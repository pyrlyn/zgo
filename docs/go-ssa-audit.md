---
title: "Audit: go/ssa against the Go specification"
tags:
  - zgo
  - research
aliases:
  - T09 audit
  - go-ssa-audit
---

# Audit: go/ssa against the Go specification

Task T09, [issue #9](https://github.com/pyrlyn/zgo/issues/9). Done on 2026-12-30 with `golang.org/x/tools` v0.54.0 and
Go 1.27.1 on macOS arm64.

## Result

**`go/ssa` is suitable, and a fork is not needed.** It differs from the specification in seven places. The frontend
corrects six of them, and one, an expression that makes `go/ssa` panic, is an error with a position. In three more places
it does something else than `gc` that the specification allows.

## How it was checked

1. **Programs written for this audit**, about 200 small cases for the items below. Stock Go and the interpreter of
   `go/ssa` (`ssadump -run`) ran each, and the outputs were compared.
2. **The 1,037 programs marked `// run` in the `test` directory of Go**, in the same interpreter. It cannot run 469 of
   them, because they need parts of the package `runtime` that it does not have. 505 passed at once. For the other 63 the
   cause was looked up one by one: a gap in the interpreter, such as a missing `clear`, or a deviation listed below.
3. **The same 1,037 programs through `zgo-front encode` and the verifier of `zgo dump gsir`.** 1,029 pass. Six import the
   cgo type `cgo.Incomplete`, one needs `js/wasm`, and `genmeth1.go` has the expression that is an error.

The interpreter is a tool for tests: it says what the instructions of `go/ssa` mean, not what zgo will do with them. So
each real deviation also has a program in [test/run](../test/run) for the compiler itself. They are `unsupported` until
`zgo build` exists.

## Real deviations

| | What `go/ssa` does | What is right | Decision | Test |
|---|---|---|---|---|
| 1 | removes `RunDefers` from a function that defers only in the body of a range-over-func loop, so the deferred calls never run | they run when the function returns | the encoder puts `rundefers` back | `range_defer.go` |
| 2 | passes that body without a conversion to an iterator whose parameter has a named type | the function has the type of the parameter | the encoder adds `changetype` | `range_defer.go` |
| 3 | evaluates the operand of `for range` and `for i := range` over an array or a pointer to one, so a nil pointer panics | with at most one variable and a constant length, the operand is not evaluated | the loader replaces the operand by the length before SSA is built | `range_array.go` |
| 4 | calls a method through a function of its own for promoted methods, bound methods and method expressions, so `recover` in the method is not called directly by the deferred function | `recover` works as if the call were direct | such functions have the flag `wrapper` in [[gsir]], and `recover` looks through them | `recover_wrapper.go` |
| 5 | gives the type `untyped nil` to both sides of a comparison of two nils, which `switch []int(nil) { case nil: }` makes | the type of the operand | the encoder uses a type that can be nil | `constant_types.go` |
| 6 | keeps a complex constant that is converted to a type parameter with a float type | a float constant | the encoder converts it | `constant_types.go` |
| 7 | panics on the expression `T.Method[A]` of a generic method, in a generic function whose type parameters it uses | a function value | an error with a position; a function that calls the method does the same | `TestGenericMethodExpr` |
| 8 | panics with a string of its own if an iterator calls the body of a range-over-func loop after it returned false or after the loop, or hides a panic of it, and does not know which of these it was after an early exit | a `runtime.Error` with a text for each case | the encoder makes `panicrange`, and stores that the loop is over after every call of the iterator | `range_func_panics.go` |

None of the eight is reported upstream yet.

One difference of number 8 stays: if the body of an inner loop leaves an outer one too, and the iterator of the inner
loop then calls the outer body, `gc` says that this body returned false, and zgo that it panicked.

A value variable that is blank counts as a variable: `for i, _ := range *p` panics for a nil pointer in `gc` too.

## Other than gc, but allowed

The decision for these is to leave them. A program that depends on them is not portable between Go compilers.

| | `gc` | `go/ssa` and zgo | Why it is allowed |
|---|---|---|---|
| A variable and a call that changes it in one expression, `return` or assignment: `a, h()`, `g + set(5)`, `x[0] = h()` | mostly reads the variable after the call | reads from left to right | the specification orders calls, receives and logical operators only |
| A nil pointer as the receiver of a method with a value receiver: `p.Value(f())` | calls `f`, then panics | panics, `f` is not called | the same |
| A nil pointer in an interface, and a call of a method with a value receiver | if it knows the type, calls the method directly, and the panic is that of a nil pointer | the panic always names the method | both are a `runtime.Error`, and only the text differs |
| `x*y + z` | uses one instruction with one rounding on arm64 | nothing: see below | an implementation may fuse, and may not |

**Fusion.** `float64(x*y) + z` has to round twice, but `go/ssa` leaves no trace of that conversion. So the backend must
never fuse a multiplication and an addition by itself, and only `math.FMA` does. [[gsir]] says so.

## Items without a deviation

| Item | What was compared |
|---|---|
| Evaluation order | calls in arguments, literals, indices, map assignments, `append`, `copy`; which operand traps first; parallel assignment, swaps through indices and fields; literals that read the variable they are assigned to |
| Named results | set by a deferred function, after `recover`, after a panic in `return`, shadowed, several |
| `panic` and `recover` | a second panic in a deferred call, `recover` in nested calls, in methods and without a panic, `defer recover()`, order of deferred calls |
| Loop variables | a new one per iteration in all three forms of `for`, captured by closures and by address, changed in the body and in the post statement |
| Labels, `goto`, `switch`, `select` | jumps out of nested loops and out of range-over-func bodies, `fallthrough`, order of the expressions in `case` |
| Shifts | counts at and above the width, negative counts, signed values, `1 << s` with the type of the context |
| Conversions | between integer sizes, from and to floats, strings with runes and bytes with invalid UTF-8, slices to arrays |
| Constants | big integers and floats, rounding to `float32`, subnormal values, limits of `uint64` |
| Arithmetic | the smallest integer divided by -1, division by zero, negative zero, NaN in comparisons, `min`, `max` and map keys, complex division |
| Comparison | blank fields, interfaces with types that cannot be compared, early exit |
| Implicit nil checks | fields, elements, blank assignments (`_ = *p`), slicing a nil array pointer, method values. They are traps of the instructions, listed in [[gsir]] |
| Traps that nothing uses | `_ = 1 / z`, `_ = [2]int(s)`: they stay |
| Values without size | comparison. Whether two pointers to them are equal is unspecified, and no rule here depends on it |
| Copies and aliases | arrays and structs in assignments, arguments, `range`, interfaces, method values and closures |
| Range-over-func | `break`, `continue`, `return`, `defer`, a panic in the body, and an iterator that goes on after `false`: deviation 8 |
| Initialization | the order of variables with dependencies between functions and files, several `init` |

The order in which packages are initialized does not come from `go/ssa`: zgo builds with `BareInits`, and the driver
orders the packages ([[gsir#Packages]]).

`unsafe.Sizeof`, `unsafe.Alignof` and `unsafe.Offsetof` of types that depend on type parameters are calls in an instance.
`go/ssa` documents that, and the encoder makes constants of them.

## When x/tools is updated

The golden files in [frontend/emit/testdata](../frontend/emit/testdata) contain deviations 1, 2, 3, 5, 6 and 8, so a fix
upstream does not go unnoticed if it changes the instructions. The pattern `wrapper` in
[frontend/emit/encode.go](../frontend/emit/encode.go) recognizes deviation 4 by the comment that `go/ssa` puts on a
function, which is not a stable interface.

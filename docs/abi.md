---
title: "Calls: how compiled functions pass values"
tags:
  - zgo
  - spec
  - abi
---

# Calls between compiled functions

What two objects of one program have to agree on when a function of one calls a function of the other.
[[arc]] has the layout of values in memory. [src/lower/lower.zig](../src/lower/lower.zig) and
[src/codegen/llvm/function.zig](../src/codegen/llvm/function.zig) implement this note.

> [!warning]
> This is internal to one version of zgo. Every package of a program has to be compiled by the same one.

## Functions of Go

- They have the calling convention `fastcc` of LLVM, which passes as much in registers as the target allows. Nothing
  outside of compiled Go code can call them directly. A function that C can call will have a second one with C's
  convention around it.
- The parameters are those of the Go function in order. A method has its receiver first.
- One result is returned as it is, and several as an LLVM struct. LLVM returns the struct through memory if it does not
  fit into registers, and both sides of a call do the same.
- A value with more than 16 scalars, such as `[20]int`, is [[#Large values|large]]. A parameter is then the address of
  the value, which the function must not change. For each large result the function gets the address of memory of the
  caller, in front of the other parameters, and writes the result there. An array with more than 16 elements is large
  even if they have no size.
- The name is that in [[gsir#Functions|GSIR]], or the one of a `//go:linkname`.
- They are hidden: a shared library does not export them. More than one package can have the code of a shared function,
  such as an instance of a generic function. The linker keeps one (`linkonce_odr`, on Linux in a COMDAT group).

| Go | MIR and LLVM |
| --- | --- |
| `bool` | `i1` |
| integers, `uintptr` | an integer of the same size: `i8` to `i64`. The type has no sign, so a caller extends nothing, and the function does not rely on the upper bits of a register |
| `float32`, `float64` | `f32` and `f64` (`float` and `double`) |
| `complex64`, `complex128` | a struct of the real and the imaginary part |
| pointers, maps, channels, functions, `unsafe.Pointer` | `ref`, or `ptr` for a pointer to memory outside of the heap |
| `string` | `{ref, i64}`: the bytes and their number |
| slices | `{ref, i64, i64}`: the elements, the length and the capacity |
| interfaces | `{ptr, ref}`: the type or the `Itab`, and the data word, as in [[arc#Interfaces]] |
| arrays | an LLVM array |
| structs | an LLVM struct of the fields, and an `i8` behind them if the last field has no size and the struct has one |

A parameter with references is `borrowed`, and a result `owned`, which [[mir#Kinds of references]] explains. A function
that only direct calls in later packages and its own can use takes a parameter over if that saves counts
([[mir#Counts that are not needed]]).

## Function values

A value of a function type is null for nil, or the address of a **closure object**: the address of the code, and the
captured values behind it. go/ssa has already moved captured variables that the program can change to the heap, so the
object has their addresses.

- The object of a function literal with captures, or of a method value, is a new one on the heap. Its type is a struct
  `struct{ F uintptr; X0 T0; X1 T1; ... }` that [src/lower/closure.zig](../src/lower/closure.zig) adds to the types of
  the package, so it has a [[arc#Descriptors|descriptor]] like every other object.
- A function that captures nothing has one object, `path.F$value`, which is data. It needs no header, because nothing
  frees data. The code there is `path.F$code`, which only calls `path.F`. Each package that uses the value has both,
  and the linker keeps one.
- The code gets the address of the object first, as a borrowed `ref`, and then the arguments. The rest is as for other
  functions. So a caller does not have to know which of the two it calls, and `path.F$code` ignores the object.
- A call checks the value for nil, loads the code from the object and calls it.

## Deferred calls

`defer` evaluates the function and the arguments, and `rundefers`, which is in front of every `return`, makes the calls,
the last one first. A nil interface panics at the `defer`, and a nil function when it is called.

**Without records.** If no `defer` of a function is in a loop, each happens at most once. Then it has a flag and room for
its operands in the frame, and every `rundefers` has the calls, each behind a check of its flag. This needs no object,
and the calls are direct ones that LLVM can inline. A call clears its flag before it starts.

**With records.** Otherwise the function has a list, in the order in which the calls have to happen. The frame has the
address of the first record, or null. That is so for a function

- with a `defer` in a loop, also one that `goto` makes. Its other `defer`s have records too, as there is one order;
- with a `defer` in the body of a range-over-func loop. The body is a function of its own, and `deferstack` gives it the
  address of this list as an integer. The frame is there as long as the body can run.

A record is a [[#Function values|closure object]] on the heap whose first captured value is the next record:

| Offset | Contents |
| --- | --- |
| 0 | the address of the code, `path.F$deferN` |
| 8 | the next record, or null. It is a counted reference |
| 16 | the operands of the call that are not the same everywhere, such as the arguments, with the alignment of their types |

The code gets the address of the record, as a borrowed `ref`, and returns nothing. It reads the operands and makes the
call. So whoever runs a list needs to know nothing about the calls. `rundefers` takes the first record off the list
before it calls it. Then the call can end in a panic, and what is still to be done is on the list.

The list belongs to the function and not to the goroutine: while an iterator runs, its own deferred calls and those of
the loop around it come in turns, and end at different times. T34 has a landing pad in each function with deferred calls,
which does what `rundefers` does. Until then a panic ends the program, and **no deferred call runs**.

## Methods in interfaces

A call of `x.M` checks the first word of `x` for nil, loads the address of the function from the
[[arc#Interfaces|`Itab`]], and calls it with the data word as the first argument, as a borrowed `ref`. This is the
convention of function values, with the word in the place of the closure object.

- If the type of the value is a pointer, map, channel or function, the method itself has this signature.
- For the others, `path.T.M$word` gets the receiver from the word and calls the method. It is the one that descriptors
  and itabs have.

## Large values

LLVM can use a whole struct or array as one value, but it splits it into scalars. That gets slow for hundreds of them, and
a struct with an array of 32,768 numbers in `compress/flate` made LLVM 22 crash. A large value of [[mir|MIR]] is
therefore the address of memory in LLVM IR, which has the value as long as something uses it. MIR itself does not know
about it.

- The operations that make a large value have room on the stack for it, one for each operation as for `stack`. `load`
  copies, because the program can write to the address afterwards. `extract` gives the address of the part.
- A large parameter of a block has its own memory, and each edge to the block copies the argument there. If a block has
  several of them, the arguments are first copied to other memory, as two values can change places in a loop.

LLVM's optimizations remove copies that nobody needs.

## Functions of the runtime

They have the convention of C, which Zig supports, and `c_abi` in their [[mir|MIR]] signature. LLVM leaves a part of
that convention to the frontend: who extends small integers, and how structs are passed. zgo avoids the question, and
rejects a signature with an integer below 32 bits, with an aggregate, or with more than two results.

| Function | What it does |
| --- | --- |
| `zgo_complex_div(f64, f64, f64, f64) -> (f64, f64)` | divides complex numbers with Go's rules for zeros, infinities and NaN. A `complex64` is converted before and after it, as `gc` does |
| `zgo_panic_divide()` | ends the program: integer division by zero |
| `zgo_panic_shift()` | ends the program: negative shift count |
| `zgo_panic_nil()` | ends the program: a nil pointer |
| `zgo_panic_text(ref text, i64 length)` | ends the program with the text: a method with a value receiver is called through a nil pointer, and only the wrapper that go/ssa makes knows its name |
| `zgo_panic_range(i64 state)` | ends the program: an iterator broke the rules of a range-over-func loop, [[gsir#Terminators|`panicrange`]] |
| `zgo_panic_bounds(i64 index, i64 limit, i32 check)` | ends the program: an index or the bound of a slice is out of range. `check` is a `BoundsCheck` in [runtime/abi.zig](../runtime/abi.zig), which says what `index` and `limit` are |
| `zgo_panic_assertion(ptr interface, ptr dynamic, ptr asserted)` | ends the program: a type assertion failed. The arguments are descriptors, and `dynamic` is null for a nil interface |

| `zgo_itab(ptr interface, ptr type) -> ptr` | the `Itab` of the type for an interface with methods, or null if the type is null or lacks one of them |

These are in [runtime/arithmetic.zig](../runtime/arithmetic.zig), [runtime/interface.zig](../runtime/interface.zig) and
[runtime/panic.zig](../runtime/panic.zig).

A string is a `ref` and a length in the following ones, and `ptr type` is the descriptor of an element. A `ref` that they
return is `owned`. One without any bytes behind it can be null.

| Function | What it does |
| --- | --- |
| `zgo_alloc(ptr type, i64 count) -> ref` | a new object with zero values. The operation `alloc` calls it |
| `zgo_retain(ref, i64 count)`, `zgo_release(ref)` | adds and removes references to the object that the address is in ([[arc#Counts]]) |
| `zgo_check(ref, i64 size)` | ends the program if the bytes are on the heap but not in one live object. Only `libzgort-rcdebug.a` has it, for code of `-rcdebug` ([[arc#Debugging]]) |
| `zgo_make_slice(ptr type, i64 len, i64 cap) -> ref` | `make([]T, len, cap)`. It panics if a number is out of range |
| `zgo_grow(ptr type, ref, i64 len, i64 cap, i64 count) -> (ref, i64)` | the elements in a larger array and its capacity, for an `append` of `count` more. It consumes the old array, and moves the elements if that was the only reference |
| `zgo_copy(ptr type, ref to, ref from, i64 count)` | copies elements with references. They can overlap |
| `zgo_move(ptr type, ref to, ref from, i64 count)` | the same, but it consumes `from`, and moves the elements if that was the only reference |
| `zgo_clear(ptr type, ref, i64 count)` | sets elements with references to zero |
| `zgo_check_unsafe(i64 address, i64 len, i64 size, i32 is_string)` | panics if the arguments of `unsafe.Slice` or `unsafe.String` are wrong |
| `zgo_equal(ptr type, ref, ref) -> i32` | 1 if two values are equal whose bytes alone do not say so |
| `zgo_compare_strings(string, string) -> i32` | below 0, 0 or above 0 |
| `zgo_concat(ref, i64 count) -> string` | the strings in an array, joined |
| `zgo_decode_rune(string, i64 index) -> (i32, i64)` | the character there, and the index of the next one |
| `zgo_string_to_bytes(string) -> (ref, i64)` | the elements of `[]byte(s)` and their capacity |
| `zgo_bytes_to_string(ref, i64) -> ref` | the bytes of `string(b)` |
| `zgo_count_runes(string) -> i64`, `zgo_string_to_runes(string, i64 count) -> (ref, i64)` | the length of `[]rune(s)`, and then its elements and their capacity |
| `zgo_runes_to_string(ref, i64) -> string`, `zgo_rune_to_string(i64) -> string` | the characters as UTF-8. Numbers that are no character give U+FFFD |

They are in [runtime/memory.zig](../runtime/memory.zig), [runtime/slice.zig](../runtime/slice.zig),
[runtime/string.zig](../runtime/string.zig) and [runtime/compare.zig](../runtime/compare.zig). Lowering also calls
`memcmp` of the C library, for values that are equal exactly if all their bytes are.

These two are in [runtime/print.zig](../runtime/print.zig) and [runtime/entry.zig](../runtime/entry.zig):

| Function | What it does |
| --- | --- |
| `zgo_print(ref items, i64 count, i32 line)` | the builtins `print` and, if `line` is 1, `println`. An item is a `PrintItem` of [runtime/abi.zig](../runtime/abi.zig): what the value is, and up to three words with its parts. Statements of several threads do not mix |
| `zgo_argument_count() -> i64`, `zgo_argument(i64 index, ref to)` | the arguments of the program, the first one with its name. The second one writes a string to `to`, whose bytes the system keeps |

## The start of a program

`libzgort.a` has the function `main` of C. It keeps the arguments and calls `zgo_main`, which the driver makes for each
program: it calls `path.init` of the packages [[gsir#Packages|in order]] and then `main.main`. When that returns, the
program ends with code 0.

A package-level variable is data with the name in GSIR. `path.init` gives it its value, and
[src/mir/static.zig](../src/mir/static.zig) does what it can of that at compile time, as [[mir#Static data]] describes. If
nothing is left, the driver does not call the function.

## Slices and strings

- `append` compares the new length with the capacity in the code of the function, and only calls the runtime to grow.
  The new capacity is that of stock Go, which rounds up to the sizes of its own allocator, because programs can see it.
  A test compares them. Stock Go gives short slices that stay on the stack other capacities, which zgo does not copy.
- Elements without references are copied and cleared by the operations `move` and `clear`. The runtime does it for the
  others, because it counts them. [[arc#Moves]] says when they are not counted.
- A slice or string with nothing in it never has the address behind its object, which would keep the next object alive.
- `a + b + c` makes one string. Lowering collects the operands of such a chain, as long as each result is only used by
  the next one in the same block.
- `range` over a string decodes characters below 0x80 in the code of the function.

## Checks

LLVM leaves undefined what happens when a program divides by zero or reads through a null pointer, and so it can remove
the operation or what is around it. Compiled code therefore never gets there: it compares first, and branches to a block
that calls one of the functions above, which are `cold`. This does not rely on a signal, so that a nil pointer to a large
struct panics too when the field is far away from address 0.

- The address in a pointer is checked before every `load`, `store`, `&p.f` and `&p[i]`. The check is left out for the
  address of a variable, a field or an element, which is never null.
- An index is extended to 64 bits, and compared with the length without a sign. That finds a negative one too.
- `s[low:high:max]` checks `max`, then `high`, then `low`, as `gc` does, so that the message is about the same one.
- A comparison of two constants is left out. The rest is up to LLVM's optimizations.
- A slice without capacity keeps the address of what it was made from. The address behind the end could be that of
  another object, which the slice would keep alive.

Until T34 a panic prints what stock Go prints in its first line and the stack trace, and the exit code is 2.

## Stack traces

An uncaught panic prints the same functions, files and lines as stock Go, at each level of optimization, and also for
calls that LLVM has inlined. [runtime/trace.zig](../runtime/trace.zig) needs two things for that:

- **Frame pointers.** Each function that calls another one keeps the frame pointer of its caller, and so does the
  runtime. A function of the source does not end with a jump to another function (`disable-tail-calls`), and LLVM does not make
  one call of two that are alike (`nomerge`), because then the trace would not have the function or the right line.
- **Tables.** For each package the compiler writes an `abi.FunctionList` with the functions that have calls: the address, the
  size of the code, the places of the calls, and from which offset of the code on which place is the right one. A place has the name of the
  function, the file, the line, and the place of the call that has been inlined. The driver makes the list of all packages,
  `zgo_functions`. A function that several packages have is in several lists, and the first one is right, as for
  the linker.

Functions without a name in the source, such as wrappers, are not shown. Deferred calls are where the
function returns: at the `return`, or at the end of the body.

## Attributes

LLVM relies on these, so a function has one only when something checks it.

| Attribute | Why it holds |
| --- | --- |
| `nounwind` | the signature in MIR says so. The verifier of MIR rejects a `call` of a function without it, and only `invoke` has a way for a panic. All functions have it until panics can be recovered (T34): so far a panic ends the program |
| `noreturn` | the signature in MIR says so, and the verifier rejects `ret` in such a function |
| `nomerge` | on all calls. It only keeps LLVM from merging them |
| `cold` | on the same functions. It only moves the calls out of the way, and changes no result |

Every function has `probe-stack` too, which makes one with a large frame use the stack at least every 32 KiB, so that
it cannot skip the guard below ([[goroutines#Overflow]]).

Integer operations never have `nsw` or `nuw`, because Go's integers wrap. Functions do not have `mustprogress`, so
that a loop without an end is not undefined.

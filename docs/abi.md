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
the loop around it come in turns, and end at different times. After a panic the function does what `rundefers` does
too ([[#Panics]]).

## Panics

A panic unwinds the stack. Every call in MIR that can panic says where the function goes on then, and LLVM makes a landing
pad of that. The code there releases the references that the function still owns, and makes its deferred calls. Then `resume` goes on
in the caller. This costs nothing as long as nothing panics, except the size of that code and of the tables.

[runtime/panic.zig](../runtime/panic.zig) uses the unwinder of the system on macOS, and the one of LLVM on Linux, which `zig cc` has. The personality is
`__gcc_personality_v0` of compiler-rt, which knows only cleanups. It calls `_Unwind_ForcedUnwind`, which does not look for a handler first: whether there is one
depends on what the deferred calls do. For each frame the runtime notes the address, for the stack trace, and the frame pointer.

- A goroutine has a list of `Panic`, the newest first, because a deferred call can panic too. A panic that gets to the frame of an older
  one goes on with the work of that one.
- **`recover`** compares frames. The function that called it has to be the deferred one: its caller is the frame that the
  newest panic has got to. Code without a name in the source can be between the two, such as the wrapper for a method of an
  interface. A `recover` in the body of a range-over-func loop gives nil, as in stock Go. So that the frames are
  there, LLVM does not inline a function with `recover` or `defer`, nor the calls that are only made after a panic.
- After each deferred call the function asks `zgo_recovered`. If the panic is recovered, the rest of the deferred calls run, and the function
  loads its named results and returns them. That ends the unwinding.
- **`runtime.Goexit`** does the same with a `Panic` that `recover` does not see. The first function of the goroutine ends it. If a deferred
  call panics and another one recovers that, `Goexit` goes on.
- The first function of a goroutine calls `zgo_end_panic` when nothing has recovered the panic. That prints the values of all panics, from the
  oldest on, and the calls that are gone, from the addresses that the runtime has noted.

The values of run-time errors are made in Go, in [overlay/go1.27/runtime/panic.go](../overlay/go1.27/runtime/panic.go), so that they
have the types that `runtime.Error` promises. So a program always has package `runtime`, also if it does not import it.

**What it costs.** This compares zgo without (T33) and with landing pads, for the programs in [test/bench/counts](../test/bench/counts), each of which did its work
300 times. macOS 27 on an M3 Max, `-O2`. The size is that of the functions of the program, without the runtime. The machine had other work, so there are
instructions instead of times.

| Program | Bytes of code | Million instructions |
| --- | --- | --- |
| `cache` | 1260 → 1424 | 1003.8 → 1004.1 |
| `graph` | 1640 → 1928 | 1242.3 → 1242.7 |
| `list` | 1052 → 1088 | 458.9 → 458.9 |
| `parse` | 2148 → 2376 | 832.0 → 836.1 |
| `search` | 920 → 960 | 871.4 → 871.9 |
| `shapes` | 1592 → 1712 | 468.7 → 469.1 |
| `slices` | 2948 → 3128 | 144.8 → 145.4 |
| `sort` | 1460 → 1596 | 534.2 → 534.6 |
| `trees` | 488 → 528 | 1490.2 → 1490.6 |

That is 9% more code and at most 0.5% more instructions. The runtime and package `runtime` add 28 KB to each program.

A panic that is recovered is slow: 2.8 µs, and 0.15 µs in stock Go. Nearly all of it is in the unwinder and the dynamic linker of macOS, which
look for the tables of each frame. With one million of them instead of 100,000, [recover_many.go](../test/run/recover_many.go) has 2.3 MB of memory at most,
as with one.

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
| `zgo_panic(ptr type, ref value)` | panics with a value, which it owns. A null type is `panic(nil)` |
| `zgo_recover() -> (ptr, ref)` | `recover()`, [[#Panics]] |
| `zgo_recovered(ptr state)` | sets the `i64` to 1 if the deferred call before it has recovered the panic |
| `zgo_end_panic()` | the end of a goroutine after a panic: ends the program, or returns if it was `runtime.Goexit` |
| `zgo_panic_divide()` | panics: integer division by zero |
| `zgo_panic_shift()` | panics: negative shift count |
| `zgo_panic_nil()` | panics: a nil pointer |
| `zgo_panic_text(ref text, i64 length)` | panics with the text: a method with a value receiver is called through a nil pointer, and only the wrapper that go/ssa makes knows its name |
| `zgo_panic_range(i64 state)` | panics: an iterator broke the rules of a range-over-func loop, [[gsir#Terminators|`panicrange`]] |
| `zgo_panic_bounds(i64 index, i64 limit, i32 check)` | panics: an index or the bound of a slice is out of range. `check` is a `BoundsCheck` in [runtime/abi.zig](../runtime/abi.zig), which says what `index` and `limit` are |
| `zgo_panic_assertion(ptr interface, ptr dynamic, ptr asserted)` | panics: a type assertion failed. The arguments are descriptors, and `dynamic` is null for a nil interface |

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

Only the [[overlay]] calls these, as a function of generated code has no `ptr` in its Go type. They are in
[runtime/reflection.zig](../runtime/reflection.zig) and [runtime/string.zig](../runtime/string.zig):

| Function | What it does |
| --- | --- |
| `zgo_new_value(ref type) -> ref` | a new object with a zero value |
| `zgo_assign(ref type, ref to, ref from)` | copies a value, with its references |
| `zgo_methods(ref interface, ref type) -> ref` | the `Itab` of a type that has the methods |
| `zgo_make_bytes(i64 len) -> (ref, i64)` | the elements of a new `[]byte` and the capacity that an `append` would give it |
| `zgo_index_byte(ref, i64, i64 byte) -> i64` | the index of the first such byte, or -1 |

These are also for the overlay. They are in [runtime/atomic.zig](../runtime/atomic.zig),
[runtime/sched/semaphore.zig](../runtime/sched/semaphore.zig) and [runtime/random.zig](../runtime/random.zig), and [[sync]] says how they work.
An address is that of a number or a reference in the memory of the program:

| Function | What it does |
| --- | --- |
| `zgo_atomic_load(ref at) -> ref`, `zgo_atomic_store(ref at, ref)`, `zgo_atomic_swap(ref at, ref) -> ref`, `zgo_atomic_cas(ref at, ref old, ref new) -> i32` | the functions of `sync/atomic` for references, with their counts. What they return is owned |
| `zgo_acquire(ref semaphore, i32 goes_first, i32 reason)` | waits until the number is not 0, and takes 1 from it. The reason is for the stack trace |
| `zgo_release_semaphore(ref semaphore, i32 hand_off)` | lets the first goroutine go on that waits, or adds 1. With `hand_off` that one runs at once |
| `zgo_wait_for_note(ref notes, i32 ticket)`, `zgo_notify_one(ref notes)`, `zgo_notify_all(ref notes)` | the lists of `sync.Cond` |
| `zgo_can_spin(i64 tries) -> i32`, `zgo_spin()` | whether a mutex should try again before its goroutine waits, and the time between two tries |
| `zgo_fatal(ref text, i64 length)` | ends the program with an error from which nothing recovers |
| `zgo_random() -> i64` | a random number. It is not for secrets |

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
- If the pointer comes from an `unsafe.Pointer` in the same function, an address below 4096 counts as null too, as in `gc`: `unsafe.Add` makes
  one from a nil pointer and the offset of a field.
- An index is extended to 64 bits, and compared with the length without a sign. That finds a negative one too.
- `s[low:high:max]` checks `max`, then `high`, then `low`, as `gc` does, so that the message is about the same one.
- A comparison of two constants is left out. The rest is up to LLVM's optimizations.
- A slice without capacity keeps the address of what it was made from. The address behind the end could be that of
  another object, which the slice would keep alive.

## Stack traces

An uncaught panic prints the same functions, files and lines as stock Go, at each level of optimization, and also for
calls that LLVM has inlined. [runtime/trace.zig](../runtime/trace.zig) needs two things for that:

- **Frame pointers.** Each function that calls another one keeps the frame pointer of its caller, and so does the
  runtime. A function of the source does not end with a jump to another function (`disable-tail-calls`), also if LLVM inlines
  it into a wrapper, which could (`notail`), and LLVM does not make
  one call of two that are alike (`nomerge`), because then the trace would not have the function or the right line.
- **Tables.** For each package the compiler writes an `abi.FunctionList` with the functions that have calls: the address, the
  size of the code, the places of the calls, and from which offset of the code on which place is the right one. A place has the name of the
  function, the file, the line, and the place of the call that has been inlined. The driver makes the list of all packages,
  `zgo_functions`. A function that several packages have is in several lists, and the first one is right, as for
  the linker.

LLVM can make more functions, such as a version of one for a constant argument. They are in the table too, which is in another
object file, so they get a name that the linker knows, with the package at its end.

`runtime.Callers` uses the same tables. The number of a call has the address in its lower 48 bits, and above it how many inlined
calls at that address come before this one. Where a panic has ended calls and its deferred calls run, they are still there, as in
stock Go, behind a call of `runtime.gopanic`. The last calls are `runtime.main` and `runtime.goexit`. These three have no file.

Functions without a name in the source, such as wrappers, are not shown. Deferred calls are where the
function returns: at the `return`, or at the end of the body.

## Attributes

LLVM relies on these, so a function has one only when something checks it.

| Attribute | Why it holds |
| --- | --- |
| `nounwind` | the signature in MIR says so. The verifier of MIR rejects a `call` of a function without it, and only `invoke` has a way for a panic. [[mir#Panics]] says which functions have it |
| `noreturn` | the signature in MIR says so, and the verifier rejects `ret` in such a function |
| `alwaysinline` | on the functions that the compiler makes for [[sync#Atomic operations|atomic operations]]. It promises nothing. They are `nounwind` too, because they have only the instruction |
| `nomerge` | on all calls. It only keeps LLVM from merging them |
| `noinline` | on functions with `defer` or `recover`, and on calls that are only made after a panic. It promises nothing |
| `cold` | on the same functions. It only moves the calls out of the way, and changes no result |

Every function has `probe-stack` too, which makes one with a large frame use the stack at least every 32 KiB, so that
it cannot skip the guard below ([[goroutines#Overflow]]).

Integer operations never have `nsw` or `nuw`, because Go's integers wrap. Functions do not have `mustprogress`, so
that a loop without an end is not undefined.

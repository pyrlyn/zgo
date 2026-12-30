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

A parameter with references is `borrowed`, and a result `owned`, which [[mir#Kinds of references]] explains.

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
| `zgo_panic_bounds(i64 index, i64 limit, i32 check)` | ends the program: an index or the bound of a slice is out of range. `check` is a `BoundsCheck` in [runtime/abi.zig](../runtime/abi.zig), which says what `index` and `limit` are |
| `zgo_panic_assertion(ptr interface, ptr dynamic, ptr asserted)` | ends the program: a type assertion failed. The arguments are descriptors, and `dynamic` is null for a nil interface |

[runtime/arithmetic.zig](../runtime/arithmetic.zig) has the first one, and [runtime/panic.zig](../runtime/panic.zig) the
others.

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

Until T34 a panic prints what stock Go prints in its first line, and the exit code is 2.

## Attributes

LLVM relies on these, so a function has one only when something checks it.

| Attribute | Why it holds |
| --- | --- |
| `nounwind` | the signature in MIR says so. The verifier of MIR rejects a `call` of a function without it, and only `invoke` has a way for a panic. All functions have it until panics can be recovered (T34): so far a panic ends the program |
| `noreturn` | the signature in MIR says so, and the verifier rejects `ret` in such a function |
| `cold` | on the same functions. It only moves the calls out of the way, and changes no result |

Integer operations never have `nsw` or `nuw`, because Go's integers wrap. Functions do not have `mustprogress`, so
that a loop without an end is not undefined.

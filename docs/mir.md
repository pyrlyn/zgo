---
title: "MIR: the form in which zgo counts references"
tags:
  - zgo
  - spec
  - ir
---

# MIR

MIR is the form of a program between [[gsir|GSIR]] and LLVM IR. GSIR has Go's operations with Go's types; in MIR
everything that Go does without saying it is an operation: nil and bounds checks, panics, and the counts of
references. [[Architecture]] shows where it sits.

[src/mir](../src/mir) has the data structures, a builder, the text form, the verifier and the analyses.
[src/lower/lower.zig](../src/lower/lower.zig) makes MIR from GSIR, and [src/codegen/llvm/function.zig](../src/codegen/llvm/function.zig)
makes LLVM IR from it. What they do not support yet is an error that names it. Checks are comparisons and branches
so far, as in [[abi#Checks]], and not `nil_check` and `bounds_check`.

```mir
file 0 "main.go"

func @"main.next"(ref borrowed) -> (ref owned)
func @"main.last"(ref borrowed) -> (ref owned) {
b0(%0: ref borrowed):
    %1: ref owned = retain %0
    br to b1(%1)
b1(%2: ref owned):
    invoke @"main.next", (%2), to b2, unwind b5 !0:7:14
b2(%3: ref owned):
    %4: ref borrowed = zero
    %5: i1 = eq %3, %4
    cond_br %5, then b3, else b4
b3:
    release %3
    ret (%2)
b4:
    release %2
    br to b1(%3)
b5:
    release %2
    resume
}
```

## The form

A **module** has the names of source files, functions and data. **Data** is memory that exists for the whole run of the
program, such as a package-level variable, with its size and alignment. Its parts have values from the start: integers,
the addresses of functions or of data plus a distance, or the addresses of constant bytes. The rest is zero. A
**function** has a signature and blocks, or no blocks if it is somewhere else. Block 0 is the entry, and its parameters
are those of the function. A **block** has parameters and operations. The last operation, and only that, leaves the
block.

Values are in SSA form: each has one definition, on every way to its uses. There are no phis. An operation that goes to
a block gives it the values of its parameters.

An operation that can panic ends its block, and says where to go on without a panic (`to`) and with one (`unwind`). So
no way out of a function is hidden, and the passes that place releases see all of them. The blocks behind `unwind`
belong to the panic: nothing else goes there, and `resume` is allowed only behind one of them.

The results of `invoke` and `invoke_indirect` are not values of the block with the call, since they do not exist after
a panic. They are the first parameters of the block after `to`; the values in the text come behind them.

### Types

| Type | Meaning |
| --- | --- |
| `i1`, `i8`, `i16`, `i32`, `i64` | integers without a sign; the operations decide |
| `f32`, `f64` | floating-point numbers |
| `ptr` | an address that never counts: code, type descriptors, itabs |
| `ref` | a Go pointer. It can keep an object alive, and can be in the middle of one |
| `{T, ...}` | a struct |
| `[N x T]` | an array |

Integers in the text have a sign and need to fit, except that an `i1` is 0 or 1. Floating-point numbers are their bits.

### Kinds of references

Every value whose type has a `ref` in it also has a kind, and no other value has one.

| Kind | Meaning |
| --- | --- |
| `owned` | The value holds a count for each of its references. Something has to consume it, exactly once on every way. |
| `borrowed` | Something else keeps the objects alive while the value is in use. |
| `unmanaged` | No reference is to a counted object: the stack, static data, memory of C, or null. |

An operation can do three things with a value that has references:

- **consume** it: the counts are not the value's any more, and nothing uses the value later;
- **borrow** it: the objects have to be alive during the operation, and the value is as before;
- **produce** it as a result.

An owned value can be borrowed, and an unmanaged value can be anything. The runtime ignores references to objects that
are not counted. A value that is not unmanaged cannot become it.

Where a function or a block has an `owned` parameter, and where a function has an `owned` result, the value is
consumed. Otherwise it is borrowed. No function has a `borrowed` result, since nothing would say how long it is good.

[[#Counting]] says when these rules hold: lowering writes a module in which a borrowed value can be consumed and an
owned one forgotten, and a pass places the counts.

## Operations

"No references" in the last column means that no operand and no result can have any.

### Constants

| Operation | Result | References |
| --- | --- | --- |
| `int N` | the integer | no references |
| `float BITS` | the number. The bits of an `f32` are the low half | no references |
| `zero` | the zero value of any type | produces any kind, as null needs no count |
| `address @"symbol"` | the address of static data, as `ptr` or `ref` | produces `unmanaged` |
| `bytes "text"` | the address of these bytes, as `ptr` or `ref`. They are read-only, and equal texts can have one address | produces `unmanaged` |
| `function @"name"` | the address of the code, as `ptr` | no references |

### Integers and floating-point numbers

The operands and the result have one type. None of these has references, except the operands of `eq` and `ne`.

| Operation | Result | References |
| --- | --- | --- |
| `add`, `sub`, `mul` | the low bits of the result | no references |
| `sdiv`, `srem` | with a sign, rounded to zero. The smallest number divided by -1 is itself, with the remainder 0. The divisor must not be 0 | no references |
| `udiv`, `urem` | without a sign. The divisor must not be 0 | no references |
| `and`, `or`, `xor` | bit by bit | no references |
| `shl`, `lshr`, `ashr` | shifted by the second operand modulo the number of bits | no references |
| `fadd`, `fsub`, `fmul`, `fdiv`, `fneg` | IEEE 754. Never fused | no references |
| `fmin`, `fmax` | the smaller or larger number. A NaN if one is a NaN, and -0 is smaller than 0 | no references |
| `eq`, `ne` | `i1`, for integers and addresses | borrows both |
| `slt`, `sle`, `sgt`, `sge` | `i1`, with a sign | no references |
| `ult`, `ule`, `ugt`, `uge` | `i1`, without a sign | no references |
| `feq`, `fne`, `flt`, `fle`, `fgt`, `fge` | `i1`. With a NaN only `fne` is true | no references |

Lowering adds what Go asks for: the check of the divisor, and the results of longer shifts.

### Conversions

| Operation | Result | References |
| --- | --- | --- |
| `trunc` | an integer with fewer bits | no references |
| `zext`, `sext` | an integer with more bits, without and with the sign | no references |
| `fptrunc`, `fpext` | from `f64` to `f32` and back | no references |
| `fptosi`, `fptoui` | an integer, rounded to zero. The nearest one if there is no room, and 0 for a NaN | no references |
| `sitofp`, `uitofp` | the nearest floating-point number | no references |
| `ptrtoint` | the `i64` with the address | borrows the operand |
| `inttoptr` | the address with the `i64` | produces `borrowed` or `unmanaged` |

### Values with parts

| Operation | Result | References |
| --- | --- | --- |
| `select %c, %a, %b` | `%a` if `%c` is 1, otherwise `%b` | borrows both, produces `borrowed`, or `unmanaged` if both are |
| `make (%a, ...)` | a struct or array of the parts | an `owned` result consumes the parts, another one borrows them |
| `extract %a, N` | part N | borrows the operand, produces `borrowed`, or `unmanaged` if that is |
| `insert %a, N, %b` | `%a` with another part N | an `owned` result consumes `%a` and `%b`, and then the replaced part must not have references. Another result borrows them |
| `unpack %a` | all parts, as several results | consumes the operand if the parts are `owned`, which all of them are then. Otherwise it borrows it |

### Memory

An address is a `ptr` or a `ref`. The operations borrow it, and it must not be null, unless `move` or `clear` has 0 bytes.

| Operation | Effect and result | References |
| --- | --- | --- |
| `stack T` | room for a `T` until the function returns, one for each operation. It has no contents yet | produces `unmanaged` |
| `local T` | the same room, but for an object: all zero each time, and `release` releases what is in it. Nothing else can consume it ([[#Objects in the frame]]) | produces `owned` |
| `alloc @"type", T, %n, SITE` | a new object with `%n` elements of the type `T` with this descriptor, all zero. The number of the site is for profiles | produces `owned` |
| `offset %a, %n` | the address `%n` bytes behind `%a` | borrows `%a`, produces `borrowed`, or `unmanaged` if that is |
| `load %a` | the value at the address | produces `borrowed` or `unmanaged` |
| `store %v, %a` | writes the value. The memory does not count its references, so it cannot be in an object unless there are none | borrows both |
| `move %a, %b, %n` | copies `%n` bytes from `%b` to `%a`. They can overlap. Nothing is counted, so they have no references | borrows both |
| `clear %a, %n` | sets `%n` bytes to 0. They have no references either | borrows `%a` |
| `ref_store %v, %a` | writes the value, and then releases the one that was there | consumes `%v`, borrows `%a` |
| `ref_swap %a, %b, T` | exchanges two values of type `T`, which has references. Both places can be the same, but not overlap otherwise. The counts stay | borrows both |
| `put %v, %a` | writes the value to memory outside of objects, which has its counts from now on. A call has to take them | consumes `%v`, borrows `%a` |
| `take %a` | the value at the address, which a call has put there. The memory has no counts any more | produces `owned` |
| `keep %a` | nothing. The objects are alive until here, for a use that only memory shows, such as a value that a `store` has put there for a call | borrows the operand |

### Counts

| Operation | Effect and result | References |
| --- | --- | --- |
| `retain %a` | adds one to the count of each reference | borrows the operand, produces `owned` |
| `retain_n %a` | adds one for each of its results, which are two or more | borrows the operand, produces `owned` |
| `transfer %a, %b` | `%a`, with the count of `%b`. Both have one reference, and `%a` was made from `%b` with `offset`, `extract` and `make`, so they are to the same object | borrows `%a`, consumes `%b`, produces `owned` |
| `release %a` | takes one from the count of each reference, and frees the objects that have none left | consumes the operand |

`retain` has a result, so that there is a value for each count. All of them have the same bits.

### Calls

| Operation | Effect and result | References |
| --- | --- | --- |
| `call @"f", (%a, ...)` | calls a function that is `nounwind` | as in the signature |
| `call_indirect %f, (%a, ...) SIGNATURE` | calls the code at a `ptr` | as in the signature |
| `yield` | lets the scheduler run other goroutines if they wait for too long ([[goroutines#Preemption]]) | no references |

A signature is `(T, ...) -> (T, ...)`. `nounwind` behind it means that no panic leaves the function, and `noreturn` that
it does not return. `c_abi` stands for the calling convention of C, which the functions of the runtime have; the others
have [[abi|the one of zgo]]. `preserves` means that the call releases nothing that was there before it. Maps, channels and strings need no operations: they are calls of runtime functions,
whose signatures say what they consume. Deferred calls need none either: lowering writes them as other calls, where the
function ends ([[abi#Deferred calls]]).

A function without blocks whose name starts with `llvm.` or `atomic:` is no function of another file. The code generator has an
instruction for it, such as `atomic:add.i32` ([[sync#Atomic operations]]).

### The end of a block

| Operation | Where it goes | References |
| --- | --- | --- |
| `br to B` | to the block | as the parameters of the blocks |
| `cond_br %c, then B, else B` | depends on an `i1` | as the parameters of the blocks |
| `switch %n, [N to B, ...], default B` | depends on an integer. No number is there twice | as the parameters of the blocks |
| `ret (%a, ...)` | back to the caller | as the results of the function |
| `unreachable` | the program never gets here, such as behind a call of a `noreturn` function | no references |
| `resume` | on with the panic, to the caller | no references |
| `invoke @"f", (%a, ...), to B, unwind B` | calls a function | as in the signature, and as the parameters of the blocks |
| `invoke_indirect %f, (%a, ...) SIGNATURE, to B, unwind B` | calls the code at a `ptr` | as in the signature, and as the parameters of the blocks |
| `nil_check %a, to B, unwind B` | panics if the address is null | borrows `%a`, otherwise as the parameters of the blocks |
| `bounds_check %i, %n, to B, unwind B` | panics unless 0 <= `%i` < `%n`. Both are `i64` | as the parameters of the blocks |

An `invoke` consumes its owned arguments with a panic too. If an operation has two ways to one block, both give it the
same values.

## Counting

`ownership.insert` in [ownership.zig](../src/mir/ownership.zig) places the counts. The module is **counted** then, and
the verifier checks the rules of the kinds as well.

- An owned value goes to the last operation that consumes it. Any other one gets a `retain` of it.
- If that operation consumes a borrowed value that was made from the owned one, such as a part of a slice, a
  `transfer` gives it the count. Each of the two has to have a single reference.
- An owned value that nothing consumes is released behind its last use. If only some ways out of a block need it, the
  others release it where they begin, or in a new block between the two. That is how a panic releases it too.
- Nothing is released where every way ends in `unreachable`, because the program ends there.
- A borrowed value is good as long as what it comes from. The address of a field keeps the object, `select` both of its
  values, and `load` what keeps the memory.
- Memory can change, and with it what keeps the result of a `load`. If something uses such a result behind a
  `ref_store`, a `ref_swap`, a `keep`, a `yield` or a call that does not `preserve`, a `retain` follows the `load`. The
  first `ref_store` to a place of a new object changes nothing, as long as nothing else can have its address.
- An `i64` from `ptrtoint` counts as the address if it becomes one again in the function, or is for a call. So an
  object is there during a call that gets its address as a `uintptr`.

```mir
counted

func @"other"() nounwind
func @"main.second"(ref borrowed, i1) -> (ref owned) {
b0(%0: ref borrowed, %1: i1):
    %2: ref borrowed = load %0
    %3: ref owned = retain %2
    call @"other", ()
    cond_br %1, then b1, else b2
b1:
    ret (%3)
b2:
    release %3
    %4: ref unmanaged = zero
    ret (%4)
}
```

### Panics

Lowering makes an `invoke` of every call that could panic, with a block behind it that releases and resumes.
`unwind.run` in [unwind.zig](../src/mir/unwind.zig) then finds the functions that no panic leaves. A function with a body is one until the program can get to
a `resume` in it, so functions that call each other need no special case. These become `nounwind`, a call of one of them
becomes a `call`, and the blocks that nothing goes to any more are gone. This is before the counts, and each package knows
about those that it imports. A function whose address is somewhere can be `nounwind` too, but a call through an address does not know it.

The passes that weigh counts ask `unwind.reachedBlocks` for the blocks that a program gets to without a panic. A release on
the way of a panic costs no time, so it must not decide whether a function owns its parameter.

### Counts that are not needed

No pass removes counts again. [borrow.zig](../src/mir/borrow.zig) finds out before where none are needed, and the verifier checks
the results with the same analyses. [[counts|Counts of references]] has what that saves.

- **Functions that preserve.** One does if it writes references only to what it has made itself, and calls only
  functions that do. Functions that call each other do as long as nothing else speaks against it. Calls of an unknown function,
  such as a method of an interface, do not.
- **Parameters of blocks** are what loops are made of, such as the `p` of `for p != nil { p = p.next }`. Lowering leaves
  them borrowed, and a borrowed one counts like the result of a `load`. It becomes `owned` if something uses it when memory can
  have changed, if nothing keeps its objects on every way to the block, or if that needs no more counts. A count in
  a loop weighs ten times as much as one in front of it.
- **Parameters of functions.** The caller keeps the arguments, unless the function needs fewer counts
  when it owns a parameter and releases no more. That is so if it returns the argument or stores it on most ways. A caller
  that is done with the value then gives it away. Lowering cannot say that, so the signature changes, in every module that
  calls the function.

A function keeps its signature if its address is somewhere, if it is a method that an interface can call, if other modules can have it too, or if a module
that comes earlier calls it. So `zgo build` lowers all packages first, and then `borrow.Program` goes through them, each after
those that it imports.

```mir
counted

func @"main.sum"(ref borrowed) -> (i64) nounwind preserves {
b0(%0: ref borrowed):
    %1: i64 = int 0
    br to b1(%0, %1)
b1(%2: ref borrowed, %3: i64):
    %4: ref unmanaged = zero
    %5: i1 = eq %2, %4
    cond_br %5, then b3, else b2
b2:
    %6: i64 = load %2
    %7: i64 = add %3, %6
    %8: i64 = int 8
    %9: ref borrowed = offset %2, %8
    %10: ref borrowed = load %9
    br to b1(%10, %7)
b3:
    ret (%3)
}
```

## Objects in the frame

[escape.zig](../src/mir/escape.zig) finds the objects that nothing can refer to when the function that makes them has returned.
They need no memory of the heap. `escape.run` changes their `alloc` before the counts are placed, and `zgo build -m`
prints what it decides ([[Usage]]).

**Where an address can go.** The analysis does not look at the order of operations. For each value it has a set of places to
which the value can lead: objects that the function makes, what a parameter refers to, everything behind that, and the rest of the world. For
each object it has the same set for the memory of the object. An object **leaks** if its address is

- in a result,
- in memory that stays: a package-level variable, what a parameter refers to, or an object that leaks,
- in an argument of a function that lets it leak, or that is not known, such as a method of an interface,
- an integer.

What one can reach from an object that leaks does too.

**Functions.** For each parameter there is a `Flow`, which says whether the address, or something behind it, can leak or be in
a result, and what the function stores there. Functions that call each other begin with flows that say nothing, and go on until nothing
changes. The flows of a package are there for those that import it. A table has those functions of the runtime that keep nothing.
The functions whose names start with `atomic:` keep nothing either.
Any other function without code lets its arguments leak, which is the case for [[channels]] and goroutines.

A closure has the address of its code in it. What the code does with the closure counts where that address is stored, so a call
of an unknown function value lets everything leak but the closure itself.

**Loops.** An object in the frame has one place, which each round of a loop uses again. So it goes to the heap if the next round can have the address from
this one: in a parameter of the block where the loop begins, or in memory that is older than the round.

**Sizes.** The stack of a goroutine will not grow, so an object has at most 1024 bytes, and all of a function together 4096. The
number of elements has to be a constant.

An object that does not leak becomes one of these:

- **`local`**, if only values of the function have its address. It is owned like a new object, and `release` stands behind the last
  use, but releases only what is in the object.
- **`stack`**, if something else has the address too: another object, a parameter of a block or the result of a call. It is
  `unmanaged`, and so is every value that can only lead to such objects. A `ref_store` of zeros releases what is in it, before each `ret`
  and where a loop makes it again.

```mir
func @"main.sum"(ref borrowed) -> (i64) nounwind
func @"main.pair"(ref borrowed, i64) -> (i64) nounwind {
b0(%0: ref borrowed, %1: i64):
    %2: ref owned = local {i64, ref}
    store %1, %2
    %3: i64 = int 8
    %4: ref borrowed = offset %2, %3
    ref_store %0, %4
    %5: i64 = call @"main.sum", (%2)
    ret (%5)
}
```

## Text form

`zgo dump mir FILE.mir` reads the text of a module, checks it and prints it. The text has everything of a module, so
reading it gives the same module.

- `counted` in a line before everything else says that the counts are in the module.
- `//` starts a comment, up to the end of the line. Each operation is in one line.
- `func @"path.f"(...) as "main.f" !FILE:LINE:COLUMN` has a name for debuggers and stack traces, and the position of the
  function. Without a name the compiler has made the function, and debuggers call that artificial.
- `variable "x" type 2 value %3 parameter 1 !0:8:2 from !0:9:11 to !0:13:3`, before the first block, is a variable of the
  source for debuggers. `%3` comes from a `stack`. That memory has the value, or with `address` the address of the variable, and
  only debuggers read it. The type is a number in the table of the [[gsir|GSIR]] file. Behind it are the declaration and the scope.
- `func shared` is a function that other modules can have too, such as an instance. The linker keeps one.
- `data shared` is the same for data, which nothing changes then.
- `data @"main.table" size 24 align 8 [0: i32 -5, 8: @"main.other" + 16, 16: "text"]` has an integer at 0, the address 16
  bytes into `main.other` at 8, and the address of the bytes of `text` at 16. `function @"main.f"` is the address of
  the code of a function.
- Names are strings with Zig's escape sequences, behind an `@`.
- Files, blocks and values have numbers. Files and blocks are in order; values can have any, but a new one for each.
- `!FILE:LINE:COLUMN` behind an operation is its position in the source.

[text.zig](../src/mir/text.zig) takes the syntax of an operation from the fields of its type in
[mir.zig](../src/mir/mir.zig), so a new operation has a text without more code.

## Verifier and passes

`verify` checks every rule in this note. `runPasses` runs a list of passes, and in
a debug build of zgo it also runs the verifier before the first one and after each.

Golden tests compare a text with patterns in comments, as LLVM's FileCheck does. [match.zig](../src/mir/match.zig)
describes them:

```
// CHECK: %[[NEW]]: ref owned = retain %0
// CHECK-NEXT: ref_store %[[NEW]],
// CHECK-NOT: release %[[NEW]]
```

## Static data

`path.init` runs once, before everything else in its package. [static.zig](../src/mir/static.zig) does at compile time
what it can of it, so that a table is in the program as data and not as code that fills it. Lowering calls it, because it
needs the sizes of the types.

- An operation can be done early if it is in a block that runs exactly once, which means that it is in no loop and that
  every way to `ret` goes through it. Constants, addresses, `make`, `extract`, `stack`, `alloc` of one object, `load`,
  `store`, `ref_store`, `move` and `clear` can be. Everything else stays.
- What `stack` and `alloc` make becomes data with a name such as `path.init$static3`, which no other thing in a program
  can have. It is left out if nothing refers to it in the end. The program can store references there, so the function that clears the package's
  variables for [[arc|the leak check]] clears it too.
- The contents of an object are known until an operation that stays uses its address, or the address of an object from
  which one can find it. It is **closed** then: later operations on it stay as well, in their places. A call closes all
  data that had a value before too, because the function can use package-level variables by name.
- Data that had no value before a call can still get one afterwards. Go initializes the variables that a function uses
  before it calls the function, so the function cannot see the difference. `gc` does the same.
- If an operation that stays needs the result of a `load`, and the object changed after that, the object is closed from
  the start.

## Analyses

- [graph.zig](../src/graph.zig): dominators and loops. The verifier of GSIR uses the dominators too.
- [liveness.zig](../src/mir/liveness.zig): the values that are still used at the start and at the end of each block.
- [escape.zig](../src/mir/escape.zig): which [[#Objects in the frame|objects can be in the frame]].
- [unwind.zig](../src/mir/unwind.zig): which functions [[#Panics|no panic leaves]].
- [borrow.zig](../src/mir/borrow.zig): what functions, parameters of blocks and new objects [[#Counts that are not needed|need no count for]].

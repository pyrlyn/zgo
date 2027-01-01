---
title: "GSIR: the frontend's output"
tags:
  - zgo
  - spec
  - ir
---

# GSIR version 1

GSIR (Go SSA IR) is the file that `zgo-front` writes and the Zig backend reads, one per package. It holds the
type-checked package as SSA: Go's operations with Go's types, before anything about memory layout or reference counts.
[[Architecture]] shows where it sits.

[frontend/emit](../frontend/emit) is the encoder, which `zgo-front encode` runs. [src/gsir](../src/gsir) has the decoder,
the verifier and the printer, which `zgo dump gsir` runs. The base of this note is what `golang.org/x/tools/go/ssa`
v0.54.0 really produces with Go 1.27. The rules about blocks, recover blocks and `defer` were checked on the 39,795
functions of `net/http`, the Go compiler and their dependencies.

Three rules explain most choices:

- **The file is complete.** The backend never asks the frontend or a Go tool again.
- **The meaning is Go's.** Where this note and the Go specification differ, this note is wrong.
- **Ownership is not here.** Retains, releases and regions appear in MIR ([PLAN.md section 4.2](../PLAN.md)).

## How the frontend builds the SSA

- Modes `ssa.InstantiateGenerics | ssa.BareInits`. Every generic function arrives as instances without type
  parameters, and `init` has no guard and no calls to the `init` of imported packages.
- `ssa.NaiveForm` is off, so local variables that need no address are SSA values. `ssa.GlobalDebug` is only on when the
  names of the variables are wanted, for `zgo build -g`. The other instructions are the same then.
- An error in the source is reported before SSA is built. A construct that GSIR rejects is an error with its position,
  and then no file is written.

## File

```
magic      4 bytes "GSIR"
version    uleb, 1
sections   nine, in the order of the table, each: length in bytes (uleb), content
checksum   CRC-32 (IEEE) of everything before it, 4 bytes, little endian
```

| # | Section | Content |
|---|---|---|
| 1 | target | string `GOOS`, string `GOARCH` (inline: length, bytes) |
| 2 | strings | count, then per string: length, bytes |
| 3 | files | count, then per file: name (string) |
| 4 | packages | count, then the entries below |
| 5 | types | count, then the entries below |
| 6 | constants | count, then per constant: type, value |
| 7 | globals | count, then the entries below |
| 8 | functions | count, then the entries below, then the bodies |
| 9 | method sets | count, then the entries below |

Encoding of the parts:

- **uleb, sleb**: LEB128, at most 64 bits, in the shortest form. Signed only where this note says so.
- **Table index**: uleb. Tables may refer to entries that come later, in any table.
- **String**: index in the string table. Strings are bytes, not always UTF-8. String 0 is empty and stands for "none".
- **Type, file, package**: index. Type 0 is "none".
- **Position**: 0 for none, otherwise file index + 1, line (from 1), column (from 1, or 0 if a `//line` comment gave
  none). Columns count bytes, and `//line` comments are applied, as `go/token` does it.
- **Operand**: 0 for none, otherwise `(index << 2 | kind) + 1` with kind 0 local value, 1 constant, 2 global,
  3 function.

The same input gives the same bytes: tables are filled in the order in which a walk first meets an entry. It goes over the
direct imports by path, the variables by name, the functions in the order of the source, the types by name, then over the
bodies. The order has no meaning. Nothing depends on the time, the machine or the build directory. Source files
have the names that `runtime.Caller` reports after `go build -trimpath`.

`zgo-front encode -o dir` writes the package `path` to `dir/path.gsir`, with `!` and the lower-case letter for every
upper-case one, as in Go's module cache.

### Versions

A reader accepts exactly one version. Another one is the error `GSIR version 2, but this zgo reads version 1`, and
nothing after the number is read. There is no conversion: the cache key contains the version of zgo, so an old file is
built again. Every change of this note that changes the meaning of any bytes increases the version.

### Malformed files

A reader treats the file as untrusted. It returns an error with the byte offset and the reason, never crashes, and never
allocates more than a fixed multiple of the file's size. It rejects:

- a wrong magic, an unknown version, a missing section, a section or file with bytes left over, a wrong checksum;
- a number that is too long, too large or not in the shortest form, and a count larger than the bytes that follow;
- an index outside its table, an unknown code, a flag that this note does not name;
- two equal strings, types, constants or symbols;
- anything that breaks a rule in this note about types, operands, blocks or functions.

The checksum finds damage. It does not replace the checks, because a frontend with a bug writes a correct checksum too.
The decoder checks the first three points, the checksum, and that strings, types and constants are there once. The
verifier checks the rest. Its errors name the entry or the instruction, and have no offset.

## Packages

Package 0 is the one that the file describes. An entry has the import path, the package name and a byte: 1 if package 0
imports it directly, otherwise 0. `unsafe` has no code and is never an entry. The runtime reports `main` as the path of a package with that name.

**Initialization.** The function `path.init` assigns the package's variables in Go's order and calls the declared
functions `path.init#1`, `path.init#2` and so on. It neither calls the imports nor checks whether it has run. The
driver orders the packages: sort all of them by import path, then repeatedly take the first one whose imports are all
initialized. The specification says that since Go 1.21, and `go/ssa` alone calls imports in the order of the source.

The linker of stock Go leaves out the packages that have nothing to initialize, in themselves and in what they import,
and zgo does too. A program can see that: `b`, which only imports `z`, comes before `c` if `z` has nothing to do, and
after it otherwise. Both decide after they have moved what they can to static data. `gc` also does that for a few calls,
such as `errors.New("text")`, which zgo leaves to the start of the program.

## Types

The predeclared types have fixed indices and are not in the file:

| | | | |
|---|---|---|---|
| 1 `bool` | 6 `int64` | 11 `uint64` | 16 `complex128` |
| 2 `int` | 7 `uint` | 12 `uintptr` | 17 `string` |
| 3 `int8` | 8 `uint8` | 13 `float32` | 18 `unsafe.Pointer` |
| 4 `int16` | 9 `uint16` | 14 `float64` | |
| 5 `int32` | 10 `uint32` | 15 `complex64` | |

`byte` and `rune` are 8 and 5. An untyped type becomes its default type. Entry 0 of the table is type 19:

| Code | Type | Content |
|---|---|---|
| 1 | pointer | element |
| 2 | slice | element |
| 3 | array | length, element |
| 4 | map | key, element |
| 5 | channel | direction (0 both, 1 send, 2 receive), element |
| 6 | struct | count; per field: name, package (index + 1, or 0 if exported), type, embedded (0 or 1), tag |
| 7 | function | count of parameters, their types, count of results, their types, variadic (0 or 1) |
| 8 | interface | count; per method: name, package (as for fields), function type |
| 9 | named | package (index + 1, or 0 for `error`), name, local number, count of type arguments, type arguments, underlying type, position |
| 10 | tuple | count, types; 0 stands for a part that is never used |
| 11 | range iterator | the result of `range` |
| 12 | defer stack | the result of `deferstack` |

- Equal types have equal indices. Names of parameters are not part of a type.
- Aliases do not exist: `any` is the interface without methods.
- An interface has all its methods, embedded ones included, sorted by name and then package path. Type parameters and
  interfaces that only are constraints, such as `comparable`, do not occur.
- The variadic parameter has its slice type.
- **Local number** is 0 for a type at package level. Types declared in functions count from 1 per name, in the order of
  the source. If the function is generic, the type arguments start with those of the function.
- The underlying type is never a named type. Without a named type or an indirection, a type does not contain itself.
  At most 1000 types are nested without a named one between them.
- Types 10 to 12 are types of local values only. The one exception is a pointer to 12, for the variable in which a
  function keeps its defer stack.
- Layout is not here. The backend computes sizes, and they have to agree with `types.SizesFor("gc", GOARCH)`, because
  `unsafe.Sizeof` is already a constant in the source.

## Constants

A constant has a type and a value in the form that the underlying type decides:

| Kind of value (`go/constant`) | Underlying type | Encoding |
|---|---|---|
| `Bool` | `bool` | byte 0 or 1 |
| `String` | `string` | string |
| `Int` | signed integers | sleb |
| `Int` | unsigned integers, `unsafe.Pointer` | uleb |
| `Int`, `Float` | floats | IEEE 754 bits, little endian, 4 or 8 bytes |
| `Int`, `Float`, `Complex` | complex | two floats |
| no value (`nil` or zero) | every other type | nothing: it is the zero value |
| `Unknown` | | rejected: it only occurs after a type error |

`go/ssa` keeps constants exactly and with any kind that has the right value, so the integer 1 can arrive as a `Float`.
The encoder rounds once, to the constant's type, to nearest and even. `nil` of `unsafe.Pointer` is 0.

## Globals

An entry has: symbol, package, type, defined (0 or 1), link name, count of embedded files, per file its name and content
(both strings), position.

- The type is a **pointer** to the variable's type, because the operand is the address.
- A global of another package has `defined` 0, and no embedded files.
- Memory starts as zero. `init` assigns every other value; the backend does what it can of that at compile time ([[mir#Static data]]).
- The link name comes from `//go:linkname`. A variable with one that names another package's variable **is** that one.
- `//go:embed` gives the files sorted by name, without directories. For `string` and `[]byte` there is exactly one.

## Functions

An entry has: symbol, package (index + 1, or 0 for the methods of `error`), kind, flags, function type, link name, position, a name per parameter (string), the count
of free variables and per free variable its name and type, parent (function index + 1, or 0).

| Kind | Meaning |
|---|---|
| 0 imported | defined in the file of its package |
| 1 defined | has a body here and nowhere else |
| 2 shared | has a body in every file that uses it: instances, wrappers, bound methods, thunks. The bodies are equal, and the linker keeps one |
| 3 external | declared without a body: assembly, the runtime or another package with a link name provides it. `zgo dump missing` lists those that nothing provides |

| Flag | Meaning |
|---|---|
| 1 | `//go:noescape`: no argument escapes. Only with kinds 0 and 3 |
| 2 | `//go:uintptrescapes` or `//go:uintptrkeepalive`: a `uintptr` argument made from a pointer keeps its object alive during the call |
| 4 | the body of a range-over-func loop. `parent` is the function that contains the loop |
| 8 | a wrapper, bound method or thunk, which only calls a method. `recover` looks through it. Only with kind 2 |

- The function type of a method starts with the receiver. An operand has this type.
- A symbol is unique in the program:

| Function | Symbol |
|---|---|
| declared, `init` | `path.Name`, `path.init`, `path.init#1` |
| method | `(path.T).Name`, `(*path.T).Name` |
| method that is not exported, from an embedded field, if `path.T` is in another package or the receiver has no name | `(path.T).other/path.name`, `(struct{embed T path.T}).path.name` |
| function literal, in the order of the source | symbol of the function around it, `$1` |
| instance | `path.Name[int, string]`, `(path.T[int]).Name`, `(path.T[int]).Name[string]` |
| bound method (`x.M` as a value), method expression | `(path.T).Name$bound`, `(path.T).Name$thunk` |

- Types in a symbol have the text form below, so equal names of local types stay different. `go/ssa` does not separate
  those by itself. It also makes several equal functions for one bound method, and the encoder keeps one of them.
- The flags 1 and 2 and the link name are the same in every file that has the function. The
  form `//go:linkname name` without a target only permits what the linker checks in stock Go, and is not in the file.
- The backend makes the names that `runtime` reports from the symbols.
- A function with free variables is only an operand of `makeclosure`. A free variable that a literal captures is the
  address of the variable; the one of a bound method is the receiver.

The bodies follow the table, for each function of kind 1 and 2 in order: length in bytes (uleb), recover block (index, or
0 for none), count of blocks, blocks. A reader can skip a body, and can read bodies in parallel.

### Blocks

A block is a count of instructions and the instructions. Block 0 is the entry. The last instruction, and no other, is a
terminator.

- Block 0 and the recover block have no predecessors. Every other block can be reached from block 0.
- Both targets of `if` are different blocks.
- `phi` instructions come first. Each has exactly one value per predecessor, sorted by block.
- Local values have numbers: parameters, free variables, then every instruction with a result, in the order of the
  blocks. The definition dominates each use. A value in a `phi` is used at the end of its predecessor.

**The recover block** runs after a deferred call has recovered a panic of this function. It loads the results
and returns, so it only has `load` and `return`, and uses what block 0 defines before its first instruction that can
trap. (`load` and `store` with a variable's address, from `local`, `new` or a global, cannot.) A function has a recover
block exactly if it has `defer` without `on`, or calls `deferstack`.

## Instructions

An instruction is: code (one byte), position, the result type if the instruction gives a value, and the operands in the
order of the table. `T` is the result type. Names are strings for debug information and may be empty.

**Order.** Instructions of a block run one after the other. The operands are values that exist already, so an instruction
evaluates nothing except itself, and everything the Go specification says about order is the order of the instructions.
A backend may change it only where no program can see that.

**Traps.** A trap is a run-time panic with a value of type `runtime.Error`, which deferred functions can recover. It
happens at its instruction: effects of earlier ones stay, and the instruction itself has none. Several reasons in one row
are checked from left to right. An instruction that is not said to trap does not. Running out of memory or stack is fatal
and can happen anywhere.

### Memory and constants

| Code | Text | `go/ssa` | Meaning | Traps |
|---|---|---|---|---|
| 1 | `local T "name"` | `ssa.Alloc` | address of a zero variable. Every execution in one call gives the same address and sets it to zero | |
| 2 | `new T "name"` | `ssa.Alloc` with `Heap` | address of a new zero variable | |
| 3 | `load p` | `ssa.UnOp` `*` | the value at `p` | nil |
| 4 | `store p, x` | `ssa.Store` | | nil |
| 5 | `phi [b0: x, b2: y] "name"` | `ssa.Phi` | the value of the edge that was taken; all of a block at once | |
| 6 | `debugref x, "name" @8:2 in @9:11-@13:3` | `ssa.DebugRef` | from here on the variable has the value `x` | |
| 7 | `debugaddr p, "name" @8:2` | `ssa.DebugRef` with `IsAddr` | the variable is at `p` | |

`local` and `new` differ in meaning only inside loops. That `go/ssa` chose `new` is a hint about escaping, and zgo's
escape analysis decides again. `load` and `store` have no synchronization.

`debugref` and `debugaddr` are for debuggers and have no effect. After the operand and the name come three positions: where
the variable is declared, and where its scope starts and ends. Without the last two it can be seen in the whole function.

### Arithmetic and comparison

Both operands have the same type, except in shifts; those of `eql` and `neq` can also differ as in `changetype`. The
result of arithmetic has that type, of comparisons a boolean one.

| Codes | Text | `go/ssa` | On | Meaning | Traps |
|---|---|---|---|---|---|
| 16, 17, 18 | `add` `sub` `mul` | `ssa.BinOp` | numbers; `add` also strings | integers wrap | |
| 19 | `quo` | `ssa.BinOp` | numbers | integers round to zero; the smallest one divided by -1 is itself | integer division by zero |
| 20 | `rem` | `ssa.BinOp` | integers | has the sign of `x`; 0 for the smallest and -1 | division by zero |
| 21 to 24 | `and` `or` `xor` `andnot` | `ssa.BinOp` | integers | | |
| 25, 26 | `shl` `shr` | `ssa.BinOp` | integers; the count has any integer type | a count beyond the width gives 0, or -1 for a negative `x` in `shr` | negative count |
| 27, 28 | `eql` `neq` | `ssa.BinOp` | comparable types; slices, maps and functions only with the zero constant | below | incomparable values in interfaces |
| 29 to 32 | `lss` `leq` `gtr` `geq` | `ssa.BinOp` | integers, floats, strings | false with NaN; strings by bytes | |
| 33 | `not` | `ssa.UnOp` `!` | booleans | | |
| 34 | `neg` | `ssa.UnOp` `-` | numbers | integers wrap; a float changes its sign, also of 0 | |
| 35 | `com` | `ssa.UnOp` `^` | integers | | |

- **Floats** are rounded to their type after every instruction. The backend must not join `mul` and `add` into one
  operation: Go allows that, but a conversion such as `float64(x*y)` forbids it, and `go/ssa` leaves no trace of a
  conversion to the same type.
- **Complex** division follows Go's `runtime`, for infinities and NaN too.
- **Structs and arrays** compare part by part and stop at the first difference. So a pair of slices in interface fields
  traps, unless an earlier field differs. Interfaces with different dynamic types are different and do not trap.

### Conversions

| Code | Text | `go/ssa` | Meaning | Traps |
|---|---|---|---|---|
| 48 | `changetype x` | `ssa.ChangeType` | the same value with another type: a named type, other tags, one direction of a channel | |
| 49 | `convert x` | `ssa.Convert` | between numbers; string to and from `[]byte` and `[]rune`; integer to string; pointer to and from `unsafe.Pointer`, and that to and from `uintptr` | |
| 50 | `changeinterface x` | `ssa.ChangeInterface` | an interface with fewer methods; nil stays nil | |
| 51 | `slicetoarray x` | `ssa.SliceToArrayPointer` | `[]E` to `*[N]E`. Nil gives nil; an empty slice that is not nil gives a pointer that is not nil | fewer than N elements |
| 52 | `makeinterface x` | `ssa.MakeInterface` | an interface that holds `x`, whose type is not an interface | |
| 53 | `typeassert x, U` | `ssa.TypeAssert` | the dynamic value if it has type `U`, or implements the interface `U` | nil, another type |
| 54 | `typeassertok x, U` | `ssa.TypeAssert` with `CommaOk` | (value or zero, whether it was one) | |

A float that does not fit into the integer type converts to some value and does not trap. Go to an array type is
`slicetoarray` and `load`.

### Composite values

| Code | Text | `go/ssa` | Meaning | Traps |
|---|---|---|---|---|
| 64 | `makeclosure f [x, y]` | `ssa.MakeClosure` | `f` with its free variables; as many values as it has | an interface that is nil, if `f` is a bound method |
| 65 | `makeslice len, cap` | `ssa.MakeSlice` | lengths have any integer type | `len` negative or too large, then `cap` smaller than `len` or too large |
| 66 | `makemap n` | `ssa.MakeMap` | `n` is a hint: none, or any integer. A negative one is ignored, as stock Go does | |
| 67 | `makechan n` | `ssa.MakeChan` | | `n` negative or too large |
| 68 | `slice x [low:high:max]` | `ssa.Slice` | of a slice, a string or an array's address; missing bounds are none | nil address, `max` beyond the capacity, `high` beyond `max` (or the capacity, or a string's length), `low` beyond `high` |
| 69 | `fieldaddr p, #i` | `ssa.FieldAddr` | address of field `i` | nil |
| 70 | `field x, #i` | `ssa.Field` | field `i` of a struct | |
| 71 | `indexaddr x, i` | `ssa.IndexAddr` | address of an element of a slice, or of the array at `x` | nil address, `i` out of bounds |
| 72 | `index x, i` | `ssa.Index` | element of an array or byte of a string | `i` out of bounds |
| 73 | `extract x, #i` | `ssa.Extract` | part `i` of a tuple | |

Bounds and indices have any integer type and are compared with their exact value, so a large `uint64` is out of bounds.

### Maps and iteration

| Code | Text | `go/ssa` | Meaning | Traps |
|---|---|---|---|---|
| 80 | `lookup m, k` | `ssa.Lookup` | the element, or zero. A nil map is empty | unhashable key in an interface, also for an empty or nil map |
| 81 | `lookupok m, k` | `ssa.Lookup` with `CommaOk` | (element, whether it exists) | as `lookup` |
| 82 | `mapupdate m, k, x` | `ssa.MapUpdate` | | nil map, unhashable key |
| 83 | `range x` | `ssa.Range` | an iterator over a string or a map | |
| 84 | `next it` | `ssa.Next` | (whether there is one, key, element). A part whose type is 0 is not used | |

`next` gives runes of a string with their byte index, and U+FFFD of width 1 for a wrong byte. For a map the order is
random; an entry deleted before it is reached does not come, one that is added may come. Loops over integers, slices,
arrays, channels and functions arrive as other instructions.

### Channels

| Code | Text | `go/ssa` | Meaning | Traps |
|---|---|---|---|---|
| 96 | `recv c` | `ssa.UnOp` `<-` | waits; zero from a closed channel, forever on nil | |
| 97 | `recvok c` | `ssa.UnOp` `<-` with `CommaOk` | (value, whether it was sent) | |
| 98 | `send c, x` | `ssa.Send` | waits; forever on nil | closed channel, also while it waits |
| 99 | `select [recv c; send d, x]` | `ssa.Select` with `Blocking` | does one case that is ready, chosen at random, or waits | the chosen case sends on a closed channel |
| 100 | `trysel [recv c; send d, x]` | `ssa.Select` | the same, or index -1 if none is ready | as `select` |

`select` and `trysel` have a count, and per case a byte (0 receive, 1 send), the channel and for a send the value. The
result is (index of the case, whether a value was received, one value per receive case). Cases with a nil channel are
never ready, so `select []` waits forever.

### Calls

| Code | Text | `go/ssa` | Meaning | Traps |
|---|---|---|---|---|
| 112 | `call callee` | `ssa.Call` | the result, a tuple of several, or no value at all | nil function, nil interface, what the builtin says |
| 113 | `go callee` | `ssa.Go` | starts a goroutine; results are lost | nil interface. A nil function is a **fatal** error |
| 114 | `defer callee`, `defer callee on s` | `ssa.Defer` | puts the call on this function's defer stack, or on `s` | nil interface. A nil function traps when the call runs |
| 115 | `rundefers` | `ssa.RunDefers` | runs and removes the deferred calls of this function, the last one first | what they do |

A callee is a byte and its content, then the count of arguments and the arguments:

| Byte | Text | Content |
|---|---|---|
| 0 | `@f(x)`, `t1(x)` | an operand: a function, or a value of function type |
| 1 | `invoke x.M(y)` | an interface value, and the index of the method in its type. `x` is not among the arguments |
| 2 | `builtin len(x)` | the number of a builtin |

- Arguments have the types of the function type. A variadic call has built its slice before.
- Without a result an instruction has type 0 and no number.
- `go` and `defer` can have the builtins that Go allows as a statement: `clear`, `close`, `copy`, `delete`, `panic`,
  `print`, `println` and `recover`.
- **A function that has `defer` without `on`, or calls `deferstack`, has `rundefers` on every way to `return`**, before
  it loads its results. `go/ssa` v0.54.0 breaks this: it removes `RunDefers` if all the `Defer`s are in the bodies of
  range-over-func loops, and then the calls never run. The encoder has to put them back
  ([issue 9](https://github.com/pyrlyn/zgo/issues/9)).

### Terminators

| Code | Text | `go/ssa` | Meaning |
|---|---|---|---|
| 128 | `jump b1` | `ssa.Jump` | |
| 129 | `if x, b1, b2` | `ssa.If` | `b1` if `x` is true |
| 130 | `return x, y` | `ssa.Return` | one value per result. It does not run deferred calls |
| 131 | `panic x` | `ssa.Panic` | panics with an interface without methods. A nil one becomes `*runtime.PanicNilError`. Deferred calls run |
| 132 | `panicrange x` | `ssa.Panic` with a text of `go/ssa` | panics with a `runtime.Error`, because an iterator broke the rules of a range-over-func loop. `x` is an `int`, the state of the loop when its body was called: -1 if the body runs, or ended with a panic, -2 behind the loop, and more than 0 if it returned false. 0 stands for an iterator that returns although the body panicked. Deferred calls run |

## Builtins

`go/ssa` has these as `ssa.Builtin`. The number is the one in the file.

| # | Text | Meaning | Traps |
|---|---|---|---|
| 1 | `append(s, t)` | `t` is a slice of the same elements, or a string for bytes. Exactly two arguments | the length overflows |
| 2 | `cap(x)` | of a slice or channel | |
| 3 | `clear(x)` | empties a map, or sets a slice's elements to zero. Nil is allowed | |
| 4 | `close(c)` | | nil, closed channel |
| 5 | `complex(x, y)` | | |
| 6 | `copy(s, t)` | the count; `t` may be a string; the memory may overlap | |
| 7 | `delete(m, k)` | nothing for a nil map or a missing key | unhashable key, also with a nil map |
| 8 | `imag(x)` | | |
| 9 | `len(x)` | of a string, slice, map or channel | |
| 10 | `max(x, ...)` | numbers or strings, at least one. NaN wins, and 0 is larger than -0 | |
| 11 | `min(x, ...)` | the same; -0 is smaller than 0 | |
| 12 | `panic(x)` | only after `go` and `defer`, otherwise it is the terminator | |
| 13 | `print(x, ...)` | writes to standard error in Go's format | |
| 14 | `println(x, ...)` | | |
| 15 | `real(x)` | | |
| 16 | `recover()` | stops the panic if a deferred call called this function directly, otherwise nil. In a loop body (flag 4) it is always nil, and a wrapper (flag 8) that is deferred counts as the function that it calls. `defer builtin recover()` stops nothing | |
| 17 | `add(p, n)` | `unsafe.Add` | |
| 18 | `slicefrom(p, n)` | `unsafe.Slice` | `n` negative or too large, nil `p` with `n` not 0 |
| 19 | `slicedata(s)` | `unsafe.SliceData` | |
| 20 | `stringfrom(p, n)` | `unsafe.String` | as `slicefrom` |
| 21 | `stringdata(s)` | `unsafe.StringData` | |
| 22 | `wrapnilchk(p, "T", "M")` | `ssa:wrapnilchk`: `p`, in the wrapper that calls a value method through a pointer. `T` is a declared type, and both texts are constants | nil |
| 23 | `deferstack()` | `ssa:deferstack`: this function's defer stack, which its loop bodies use | |

These never reach the file as builtins:

- `new` is `ssa.Alloc`, and `make` is `ssa.MakeSlice`, `ssa.MakeMap` or `ssa.MakeChan`. With a constant capacity it is
  `new` of an array and `slice`.
- `len` and `cap` of arrays and their addresses are constants.
- `unsafe.Sizeof`, `unsafe.Alignof` and `unsafe.Offsetof` are constants. In an instance `go/ssa` still calls them, and the encoder computes
  the constant from the type of the argument with the target's `types.Sizes`. It leaves out the instructions that
  compute the argument, because Go does not evaluate it: `unsafe.Sizeof(*(*T)(nil))` does not trap.

## Other values of `go/ssa`

| `go/ssa` | GSIR |
|---|---|
| `ssa.Parameter`, `ssa.FreeVar` | local values with the first numbers |
| `ssa.Const` | constant |
| `ssa.Global` | global |
| `ssa.Function` | function |
| `ssa.Builtin` | part of a callee, never an operand |

## Rejected

The encoder reports each of these as an error with its position. None can occur in a program that the modes above build.

| What | Reason |
|---|---|
| `ssa.MultiConvert`, `ssa.TypeAssert` on a type parameter, generic functions and types | they depend on type parameters, and instances have none |
| `ssa.DebugRef` of an expression that is not a variable | positions do the same job |
| the constant kind `Unknown` | only after a type error |

## Method sets

The section says which function to call for each method of a type that can be in an interface: count of entries, sorted by
type index; per entry the type, a count, and per method its name, package (index + 1, or 0 if exported) and function. The
methods are sorted like those of an interface, and promoted ones are included.

- A file has the sets of the named types that its package declares, and of pointers to them. It has these types even if
  nothing else in the file uses them, because other packages refer to the [[arc#Symbols|descriptors]] that this one makes.
  Generic types and those of functions are not among them.
- It also has those of instances, unnamed types and types of functions that can get into an interface: the type of an
  operand of `makeinterface` in the file, the type of a `typeassert` that is not an interface, whose descriptor is
  compared with that of a value, and every type that reflection reaches from there, such as those of elements,
  fields and parameters, and pointers to named types. Several files can have the same set, and they are equal.
- Interfaces and types without methods have no entry.
- The function takes a receiver of exactly the entry's type. For the pointer to a type with value methods it is a
  wrapper (kind 2).

## Text form

`zgo dump gsir` prints it. It is for tests and bug reports, there is no parser. The frontend and the backend print the
same text from the same file.

- First the line `gsir 1 GOOS/GOARCH`, then `package path name`, one `import path` per direct import, the named types with
  their underlying types, the method sets, the globals of the package and the functions, each group sorted by its name
  and each entry after an empty line. Functions of kind 0 are only there if they have a flag.
- Types are written as in Go without names of parameters: `func(int, ...string) (error)`. Results always have
  parentheses, and so do elements of channels. `interface{}` is the empty interface, `_` is type 0. A name has its
  package path: `net/http.Client`, `struct{net/http.err error}`; a local type also has its number: `ex.T#1`. An embedded
  field has `embed` in front of its name: `struct{embed Client net/http.Client}`, because an alias can give it another one.
- Local values are `t0`, `t1`, ... Globals and functions are `@` and the symbol. A missing operand is `_`.
- Constants of the types `int`, `string` and `bool` stand alone, others have the type: `float64(1.5e0)`, `int32(65)`,
  `complex128(1e0, 0e0)`. A constant without a value is `zero(T)`.
- Floats are the shortest decimal number that gives the same bits, with one digit before the point and an exponent.
- Strings have `\"`, `\\`, `\n`, `\t`, and `\x` with two digits for every byte outside of printable ASCII.
- Positions are `@line:column`, with the file's last path element in front where the file is not the function's.

## Examples

All of them are in the file `ex.go` of the package `ex`. A prototype of the printer made the text from the SSA of
`go/ssa` v0.54.0.

### A loop

```go
func Sum(s []int) (n int) {
	for _, x := range s {
		n += x
	}
	return n
}
```

```
func @ex.Sum(t0 []int "s") (int) {  @ex.go:3:6
b0:
  t1 = call builtin len(t0) : int
  jump b1
b1:
  t2 = phi [b0: 0, b2: t8] "n" : int  @3:20
  t3 = phi [b0: -1, b2: t4] "rangeindex" : int
  t4 = add t3, 1 : int
  t5 = lss t4, t1 : bool
  if t5, b2, b3
b2:
  t6 = indexaddr t0, t4 : *int  @4:20
  t7 = load t6 : int
  t8 = add t2, t7 : int  @5:3
  jump b1
b3:
  return t2  @7:2
}
```

The result `n` has no address, so it is a `phi`. `indexaddr` keeps its check, and removing it is the backend's work.

### An interface and a type assertion

```go
type Shape interface{ Area() float64 }

type Square struct{ Side float64 }

func (s Square) Area() float64 { return s.Side * s.Side }

func Total(a Shape, b any) float64 {
	t := a.Area()
	if q, ok := b.(Square); ok {
		t += q.Area()
	}
	return t
}
```

```
type ex.Shape = interface{Area() (float64)}  @ex.go:10:6

type ex.Square = struct{Side float64}  @ex.go:12:6

methods *ex.Square:
  Area = @(*ex.Square).Area

methods ex.Square:
  Area = @(ex.Square).Area
```

```
func @ex.Total(t0 ex.Shape "a", t1 interface{} "b") (float64) {  @ex.go:16:6
b0:
  t2 = call invoke t0.Area() : float64  @17:13
  t3 = typeassertok t1, ex.Square : (ex.Square, bool)  @18:16
  t4 = extract t3, #0 : ex.Square
  t5 = extract t3, #1 : bool
  if t5, b1, b2
b1:
  t6 = call @(ex.Square).Area(t4) : float64  @19:14
  t7 = add t2, t6 : float64  @19:3
  jump b2
b2:
  t8 = phi [b0: t2, b1: t7] "t" : float64  @17:2
  return t8  @21:2
}
```

The wrapper for the pointer is shared. A nil pointer in an interface has to panic with the names of type and method:

```
func @(*ex.Square).Area(t0 *ex.Square "s") (float64) shared wrapper {  @ex.go:14:17
b0:
  t1 = call builtin wrapnilchk(t0, "ex.Square", "Area") : *ex.Square
  t2 = load t1 : ex.Square
  t3 = call @(ex.Square).Area(t2) : float64
  return t3
}
```

### `defer`, `recover` and named results

```go
func Div(a, b int) (q int, err error) {
	defer func() {
		if r := recover(); r != nil {
			err = r.(error)
		}
	}()
	return a / b, nil
}
```

```
func @ex.Div(t0 int "a", t1 int "b") (int, error) recover b1 {  @ex.go:24:6
b0:
  t2 = local int "q" : *int  @24:21
  t3 = new error "err" : *error  @24:28
  t4 = makeclosure @ex.Div$1 [t3] : func()
  defer t4()  @25:2
  t5 = quo t0, t1 : int  @30:11
  store t2, t5  @30:2
  store t3, zero(error)  @30:2
  rundefers  @30:2
  t6 = load t2 : int
  t7 = load t3 : error
  return t6, t7  @30:2
b1:
  t8 = load t2 : int
  t9 = load t3 : error
  return t8, t9
}
```

```
func @ex.Div$1() free [t0 *error "err"] {  @ex.go:25:8
b0:
  t1 = call builtin recover() : interface{}  @26:18
  t2 = neq t1, zero(interface{}) : bool  @26:24
  if t2, b1, b2
b1:
  t3 = typeassert t1, error : error  @27:12
  store t0, t3  @27:4
  jump b2
b2:
  return
}
```

`quo` traps if `b` is 0. The deferred call recovers, and `b1` returns the results as they are then.

### A generic function and package variables

```go
var calls = 1

func Max[T int | string](a, b T) T {
	if a > b {
		return a
	}
	return b
}

var big = Max("a", "b")
```

```
global @ex.big string  @ex.go:42:5

global @ex.calls int  @ex.go:33:5
```

```
func @ex.Max[string](t0 string "a", t1 string "b") (string) shared {  @ex.go:35:6
b0:
  t2 = gtr t0, t1 : bool  @36:7
  if t2, b1, b2
b1:
  return t0  @37:3
b2:
  return t1  @39:2
}
```

```
func @ex.init() {
b0:
  store @ex.calls, 1  @ex.go:33:5
  t0 = call @ex.Max[string]("a", "b") : string  @ex.go:42:14
  store @ex.big, t0  @ex.go:42:5
  return
}
```

### `select`

```go
func Wait(a chan int, stop <-chan struct{}) int {
	select {
	case v := <-a:
		return v
	case <-stop:
		return -1
	}
}
```

```
func @ex.Wait(t0 chan (int) "a", t1 <-chan (struct{}) "stop") (int) {  @ex.go:44:6
b0:
  t2 = select [recv t0; recv t1] : (int, bool, int, struct{})  @45:2
  t3 = extract t2, #0 : int
  t4 = eql t3, 0 : bool
  if t4, b1, b2
b1:
  t5 = extract t2, #2 : int
  return t5  @47:3
b2:
  t6 = eql t3, 1 : bool
  if t6, b3, b4
b3:
  return -1  @49:3
b4:
  t7 = makeinterface "blocking select matched no case" : interface{}
  panic t7
}
```

### `defer` in a range-over-func loop

```go
func First(seq func(yield func(int) bool)) int {
	for x := range seq {
		defer println(x)
		return x
	}
	return 0
}
```

```
func @ex.First(t0 func(func(int) (bool)) "seq") (int) recover b2 {  @ex.go:53:6
b0:
  t1 = new int "" : *int  @53:44
  t2 = call builtin deferstack() : deferstack
  t3 = new deferstack "defer$stack" : *deferstack
  store t3, t2
  t4 = new int "jump$1" : *int
  t5 = makeclosure @ex.First$1 [t4, t3, t1] : func(int) (bool)
  call t0(t5)  @54:11
  t6 = load t4 : int
  t7 = eql t6, -1 : bool
  if t7, b3, b4
b1:
  store t1, 0  @58:2
  rundefers  @58:2
  t8 = load t1 : int
  return t8  @58:2
b2:
  t9 = load t1 : int
  return t9
b3:
  panicrange 0
b4:
  store t4, -2
  t10 = eql t6, 0 : bool
  if t10, b5, b6
b5:
  store t4, -2
  jump b1
b6:
  t11 = eql t6, 1 : bool  @56:3
  if t11, b7, b1
b7:
  rundefers  @56:3
  t12 = load t1 : int
  return t12  @56:3
}
```

```
func @ex.First$1(t0 int "") (bool) free [t1 *int "jump$1", t2 *deferstack "defer$stack", t3 *int ""] loopbody of @ex.First {  @ex.go:54:11
b0:
  t4 = load t1 : int
  t5 = eql t4, 0 : bool
  if t5, b1, b2
b1:
  store t1, -1  @57:2
  t6 = load t2 : deferstack
  defer builtin println(t0) on t6  @55:3
  store t3, t0  @56:3
  store t1, 1  @56:3
  return false  @56:3
b2:
  panicrange t4
}
```

The loop body puts its call on the stack of `First`. The two `rundefers` are the ones that `go/ssa` removes and the
encoder puts back. The encoder also makes both `panicrange` from panics of `go/ssa`, and adds the store in `b4`.

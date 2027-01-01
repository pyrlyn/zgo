---
title: Memory layout and type descriptors
tags:
  - zgo
  - spec
  - runtime
---

# Memory layout and type descriptors

The compiler and the runtime have to agree on how values and types look in memory.
[runtime/abi.zig](../runtime/abi.zig) is the only definition: the runtime uses its types, and the compiler asks Zig for
the offsets of their fields. This note says what they mean, and how the runtime counts references. [[mir#Counting]]
says where the compiler places the counts ([PLAN.md, section 6](../PLAN.md#6-arc-memory-model)).

Every target has 64-bit little-endian words, and so does the computer on which zgo runs.

## Layouts

[src/lower/layout.zig](../src/lower/layout.zig) computes size, alignment, field offsets and references of every type in a
[[gsir|GSIR]] file. The numbers are those of Go's own compiler, because programs see them through `unsafe`, and the
frontend has already computed `unsafe.Sizeof` with them.

- Numbers and `bool` have their size as alignment, and complex numbers that of their parts.
- Pointers, maps, channels and functions are one word, strings and interfaces two, slices three.
- A field is at the next offset that its alignment allows. The size of a struct is a multiple of its largest alignment.
- If the last field has size 0 and the struct does not, the struct gets one more byte first. Otherwise the address of
  that field would be the one of the next object.
- A type has less than 2^50 bytes. Larger ones are an error, and so is a descriptor with references behind 4 GiB of
  something that is not an array.

**Closure objects.** A function value is the address of a struct with the address of the code, which is no reference,
and the captured values. [[abi#Function values]] describes it.

**References.** A word is a reference if it can keep an object alive: pointers, `unsafe.Pointer`, maps, channels,
functions, the first word of strings and slices, and the second word of interfaces. The first word of an interface is a
descriptor or an `Itab`, and those are not on the heap. A `uintptr` is never a reference. Neither is a pointer to a type
with a field of type `internal/runtime/sys.nih`, with which Go's runtime marks memory outside of the heap.

## Interfaces

`Interface` has a table and a data word. The table is null in a nil interface. It is the descriptor of the value if the
interface has no methods, and an `Itab` if it has some: the descriptors of the interface and of the value, and then the
address of a function for each method of the interface, in its order.

The data word is the value itself if that is exactly one reference (`Flags.direct`), such as a pointer, a map or a
struct with one pointer. Otherwise it is the address of the value. So a pointer in an interface needs no object. The
object of a constant is data.

**Itabs.** The compiler writes the itab for each conversion of a value to an interface with methods. If only the running
program knows the type, for an assertion or a conversion from another interface, `zgo_itab` of
[runtime/interface.zig](../runtime/interface.zig) makes one from the methods in both descriptors, and keeps it. It also
keeps that a type lacks a method. Reading its table takes no lock.

A comparison never uses the address of an itab, only the types in it, because two itabs can be for the same types.

## Descriptors

[src/codegen/llvm/descriptor.zig](../src/codegen/llvm/descriptor.zig) writes a `Type` for each type that a program needs.

| Field | Contents |
| --- | --- |
| `size`, `alignment`, `kind` | the numbers of `reflect.Type`; `kind` is a `reflect.Kind` |
| `unit`, `pointer_bytes`, `pointers` | the bitmap, see below |
| `hash` | a number for tables of types |
| `flags` | `direct`: an interface holds the value itself. `cycle_capable`: an object can be in a reference cycle. Until T59 analyses the program, that is every type with references |
| `drop` | releases what an object has and the bitmap does not say, for types of the runtime. Always null so far |
| `comparison`, `parts` | how `==` and map keys work, see below |
| `name` | what `reflect.Type.String` returns, which messages of panics need |
| `package` | the path of the package that declares the type, or nothing for a type without a name. Failed type assertions need it when two types have the same name |
| `methods` | those that a value has in an interface, or that the interface has, sorted by name and then package |
| `reflection` | what only `reflect` and `internal/reflectlite` need, or null if the program has neither package |

**The bitmap** has a bit for each word of `pointer_bytes`, the lowest bit first. It describes the first `unit` bytes of
a value and then repeats, so an array has the bitmap of one element, whatever its length. `Type.references` finds the
references in values that are next to each other, such as the elements of a slice.

**Comparisons.** `comparison` is null if Go does not allow `==`. Otherwise it is one of seven constants of the runtime,
in [runtime/compare.zig](../runtime/compare.zig), each with a function for `==` and one for the hash. The compiler makes
no code for a type:

| Constant | For |
| --- | --- |
| `zgo_compare_bytes` | all bytes count: integers, pointers, channels, and structs and arrays of them without gaps |
| `zgo_compare_string`, `zgo_compare_float32`, `zgo_compare_float64` | both zeros are equal and have one hash; a NaN is equal to nothing |
| `zgo_compare_any`, `zgo_compare_interface` | the types have to be the same, and then their values equal. A type that cannot be compared is a run-time panic |
| `zgo_compare_parts` | other structs and arrays, and complex numbers: everything in `parts` has to be equal. Gaps and fields with the name `_` are in no part |

**Methods.** A method in a descriptor gets the data word of an interface as its receiver. If the type is a pointer, map,
channel or function, that is what the method takes anyway, and `function` is its symbol. Otherwise it is that symbol with
`$word` at the end, a function that gets the receiver from the word and calls the method. Lowering makes it in each file
that has the method set, and the linker keeps one.

## Counts

Every object on the heap has a `Header` of 16 bytes in front: the number of references to it, and the descriptor of its
values. An object can have several, such as the elements of a slice. [runtime/rc/objects.zig](../runtime/rc/objects.zig) counts:

- `zgo_retain(address, n)` adds `n` references, and `zgo_release(address)` removes one. The address can be anywhere in the
  object, and [[heap#The page map|the page map]] leads to the header.
- **Nothing else is counted.** A string constant, a package-level variable, the stack with [[mir#Objects in the frame|its objects]], memory of C and null are not in the
  page map, so both do nothing. Objects that live forever need no mark for that.
- All counts are atomic. Adding needs no order, because the caller has a reference already. Removing one is a release
  operation, and whoever removes the last one sees with an acquire load what the others did before. A count of 1 is
  not decremented: nobody else can have a reference then.

**Freeing.** When the last reference is gone, the object's own references are released, and then its memory is free. The
compiler makes no function for that. The descriptor says where the references are, and the slot how many values there can be:
if there are references, a new object is zero up to the end of its slot, so nothing has to keep the length.

This is no recursion. An object without references gets into a list, in which the word of the count has the address of the next
one, and one loop takes them out. So a list of any length needs no stack.

**The budget.** One `zgo_release` looks at no more than 10,000 references and objects. Then it stops, also in the middle of
a large object, and keeps the rest:

- The next `zgo_release` that frees something goes on, with the same budget.
- Every new object goes on with 100, and with two for each word that it has itself if it can have references. So a program that
  replaces its objects all the time frees them at least as fast as it makes them.
- A processor of [[goroutines#Scheduler|the scheduler]] does it before it gets idle.

`ZGODEBUG=releasebudget=N` in the environment of a program sets another budget, and 0 means no limit.

**Leaks.** With `ZGODEBUG=leakcheck=1` a program that comes to its end releases what the variables of its packages refer to,
frees everything without a budget, and exits with code 2 if objects are left. Only objects in reference cycles may be, until
there is a collector for those. The variables, and the [[mir#Static data|static data]] made of objects, are cleared by a function that the driver makes, `zgo_clear_variables`. All
programs in `test/run` run like that, unless they say that they are `cyclic`. [[#Debugging|`-rcdebug`]] says which objects are left.

**Threads.** `Objects` has the cache of the heap, the list and a counter of the objects that exist. Only one thread can use it at
a time, and the scheduler gives one to each processor. Objects can be released by any of them. A pointer that two threads read and write
without a lock is not safe yet ([PLAN.md, section 6.7](../PLAN.md#67-concurrency-and-races), T60).

## Moves

A reference that only changes its place keeps its count. The compiler and the runtime find these cases:

- **A value that nothing uses any more** goes to where it is stored, to the caller or to the function that takes it over. This
  also holds for a part of a slice or a string: `s = s[1:]` counts nothing ([[mir#Counting]]).
- **`append` to a full array.** If the slice had the only reference to it, `zgo_grow` moves the elements to the larger array
  and leaves zeros behind. If another slice has the array too, both have the elements then, and each is counted.
- **New elements of `append`.** `append(s, a, b)` stores the values directly behind those of the slice. SSA has an array
  for them, which lowering leaves out.
- **Swaps.** `a[i], a[j] = a[j], a[i]`, also with a variable for one of the values, exchanges the bits. Lowering finds
  two loads and two stores of the same two addresses. Nothing between them may change memory or call something, and nothing
  between the stores may panic, because the first store stays then.

`x.list = append(x.list, v)` still counts the elements when the array grows. The field has a reference to the old array until the
store, so there are two.

For everything else, a new reference is counted before the old one in its place is released. So `x = x` and
`copy(s, s[1:])` never free an object that is still in use.

The function `Counts` in [test/data/cases/cases.go](../test/data/cases/cases.go) says for each such case how many references it
copies, and the test compares that with the number that the runtime added.

## Debugging

A wrong count is noticed far from its cause, or not at all. `zgo build -rcdebug` links `libzgort-rcdebug.a` instead of
`libzgort.a`: the same runtime with the checks of [runtime/rc/debug.zig](../runtime/rc/debug.zig). They are compiled into that
library only, so the normal one does not even ask whether they are on. Its test fails if it has any of them.

- **A record** in front of the header of each object has its size, a second count, and the calls that led to its allocation
  and to the release of its last reference.
- **Each retain and release** checks that the address is inside of a live object, and that both counts are the same.
- **Each load, store, move, clear and swap** calls `zgo_check` before, which the compiler adds with this option. The runtime does it for
  the strings and arrays that it reads. So a use of a freed object, or behind the end of one, is found where it happens.
- **Freed objects** are filled with the byte `0xdb`. They stay in a quarantine until it has 64 MB, so their addresses are not used again soon.
  What the program does not check, such as a write by C, is found when the object leaves the quarantine: then a byte has changed.
- **Leaks.** At the end, the runtime counts the references that the objects which are left have to each other. An object with
  more than those is a leak: something had a reference and did not release it. What is only reachable from leaks is not reported
  one by one. The rest is kept alive by cycles. Both have a report with the places of the allocations, and only leaks change
  the exit code to 2. A program that a panic or an exit ends has no report.
- **AddressSanitizer.** If a part of the program is built with it, such as C code, the memory of freed objects and behind
  the end of each object is poisoned for it.

With `ZGODEBUG=rccounts=1` a program that is built like this also prints how many objects it has made, and how many references it has added and
released.

A clean program prints nothing else. The harness runs every program of `test/run` like this, and
[test/rcdebug](../test/rcdebug/test.sh) has a program with each mistake.

## Symbols

Two types are equal exactly if the addresses of their descriptors are, so a program has one descriptor for each type.

- The symbol is `type:` and the type in the [[gsir#Text form|text form of GSIR]], which has the full path of every
  package. If the text has quotes, which are around tags, or more than 200 bytes, it is `type:sha256:` and the SHA-256
  of the text.
- The module of the package that declares a type has its descriptor, and that of the pointer to it. Only the file of that
  package has the methods. Other modules refer to the symbol.
- Every module that uses another type has its descriptor: unnamed types, instances of generic types, and types that a
  function declares. They are equal, and the linker keeps one.
- A file does not have the [[gsir#Method sets|method set]] of such a type if it never puts a value of it into an
  interface, for example because it only makes a slice of them. Its descriptor then has the symbol `layout:` and the same
  text. It can only say how values are in memory, and its address is never compared. Otherwise the linker could keep it
  instead of the one with the methods.
- The groups of a [[maps|map]] have a descriptor of their own with the symbol `group:` and the text of the map type without a name, so
  that map types with names share it. Each module that uses such a map has it.
- An itab is `itab:`, the text of the interface, a colon and the text of the type, or the SHA-256 of that. Each module
  that needs one has it.
- All of them are hidden, and the linker removes what nothing refers to.

## Differences from Go

- In the arguments of a generic type, `reflect.Type.String` gives a type of a function a number, as in
  `main.Set[main.key·1]`. The number can be another one than Go's.
- A failed type assertion between two types with the same text says "types from different scopes" if `package` is the
  same. A pointer has none, so for pointers to types of different packages the message is the same one. `gc` compares the
  packages of the method tables there, if the types have methods.
- A goroutine that reads a reference while another one changes it has a data race. Here the object can be freed before the first
  one has counted it, and with `gc` it cannot. The functions of [[sync#References that change|package `sync/atomic`]] are for that.

## Tests

[descriptor_test.zig](../src/codegen/llvm/descriptor_test.zig) makes 1,200 types with a fixed seed, and compares them with
stock Go for macOS and Linux on arm64 and x86_64:

- Go compiles a file for each target that is only right if `unsafe.Sizeof`, `Alignof` and `Offsetof` give the same
  numbers.
- [test/layout/main.go](../test/layout/main.go) finds the references of every type by walking it with `reflect`, and
  compares them with what Go's garbage collector uses. The bitmaps have to be the same.
- For the host, two packages with the same types become two objects.
  [test/layout/main.zig](../test/layout/main.zig) is linked with both and the runtime. It checks that each type has one
  address, compares and hashes values, and prints every descriptor, which has to give the text that the Go program
  prints. For each type it also makes an object with three values, whose references each have an object of their own. All other
  words are the address of one more object. Releasing the first has to free exactly the ones that a reference is for.

The tests of [runtime/rc/objects.zig](../runtime/rc/objects.zig) release a list of 10 million objects on a thread with a stack of
128 KiB, check the budget, and let eight threads count shared objects, also with ThreadSanitizer.

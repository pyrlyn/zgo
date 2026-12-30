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
the offsets of their fields. This note says what they mean. Counting references itself is still a plan
([PLAN.md, section 6](../PLAN.md#6-arc-memory-model)).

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
| `drop` | how to destroy a value whose references are not all in the bitmap. Always null so far |
| `comparison`, `parts` | how `==` and map keys work, see below |
| `name` | what `reflect.Type.String` returns, which messages of panics need |
| `package` | the path of the package that declares the type, or nothing for a type without a name. Failed type assertions need it when two types have the same name |
| `methods` | those that a value has in an interface, or that the interface has, sorted by name and then package |
| `reflection` | what only `reflect` needs, or null. It is the choice of the compiler for the whole program |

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
- An itab is `itab:`, the text of the interface, a colon and the text of the type, or the SHA-256 of that. Each module
  that needs one has it.
- All of them are hidden, and the linker removes what nothing refers to.

## Differences from Go

- In the arguments of a generic type, `reflect.Type.String` gives a type of a function a number, as in
  `main.Set[main.key·1]`. The number can be another one than Go's.
- A failed type assertion between two types with the same text says "types from different scopes" if `package` is the
  same. A pointer has none, so for pointers to types of different packages the message is the same one. `gc` compares the
  packages of the method tables there, if the types have methods.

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
  prints.

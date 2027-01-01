---
title: Counts of references
tags:
  - zgo
  - perf
  - arc
---

# Counts of references

How often programs change the count of an object, before and after task T24.
[[mir#Counts that are not needed]] describes what has changed in the compiler.

## What is measured

[test/bench/counts](../../test/bench/counts) has small programs with loops, trees, lists and slices. For each one there are two
kinds of numbers:

- **In the code:** the operations `retain` and `release` in the MIR of its package, from `zgo dump mir`. Most of them are only
  on some ways through the program.
- **When it runs:** the new objects, and the references that were added and released. `zgo build -rcdebug` and `ZGODEBUG=rccounts=1` count them
  in the runtime. This includes the work of the runtime itself, such as the references in an object that is freed.

The numbers do not depend on the computer. `zig build test` compares them with
[expected.md](../../test/bench/counts/expected.md), so a change that adds counts is seen. This prints them:

```
test/bench/counts/measure.sh zig-out/bin/zgo
```

## Results

Before → after. Before is the compiler with T23, after is with T24. A number that is alone has not changed.

| Program | `retain` in the code | `release` in the code | Objects | References added | References released |
| --- | --- | --- | --- | --- | --- |
| `cache` | 14 → 15 | 8 | 4456 | 13930 | 18386 |
| `graph` | 10 → 9 | 7 → 6 | 9143 | 21567 → 21557 | 30710 → 30700 |
| `list` | 9 → 5 | 9 → 5 | 1001 | 21668 → 10991 | 22669 → 11992 |
| `parse` | 13 → 4 | 15 → 6 | 4445 | 14240 → 5060 | 18685 → 9505 |
| `search` | 12 → 7 | 8 → 4 | 915 | 86155 → 13764 | 87070 → 14679 |
| `shapes` | 2 | 5 | 3629 | 6000 | 9629 |
| `slices` | 2 → 1 | 8 → 5 | 2032 | 2000 → 1 | 4032 → 2033 |
| `sort` | 5 | 5 | 3002 | 3320 | 6322 |
| `trees` | 2 → 0 | 4 → 2 | 12267 | 12246 → 0 | 23901 → 11655 |

## What made the difference

- **Loops over lists and trees** (`list`, `search`, `trees`, `slices`). The variable of such a loop had a count in each round. It
  borrows now from what it walks over, also when it gets a value that the next round compares, such as the largest one so far.
- **Functions that only read** (`parse`, `trees`, `search`). What was loaded before a call is still good after it, so a walk
  down a tree that calls itself counts nothing.
- **Functions that return their argument** (`search`, `parse`), such as `t.left = insert(t.left, x)`. They own it
  now, which saves a pair in each call.
- **New objects.** `&node{v, next}` in a loop changes no memory that something else has, so it does not
  need a count for the variable of the loop.

The loop in `sum` of `slices.go`, which reads the fields of all objects in a slice of pointers, has no count in its MIR.
The whole program adds one reference.

## What is left

- `cache`, `sort` and most of `graph` store references that they load: each place in memory needs a count.
- `shapes` calls methods of interfaces. Nothing says what such a method does, so a loaded value gets a count before the call.
- `x.list = append(x.list, v)` counts the elements when the array grows ([[arc#Moves]]).
- The array that the compiler makes for `append(s, v)` is an object, which T25 can put on the stack.

## Memory that is used again

The plan also had the idea to use the memory of an object that dies for a new one of the same size class. The [[heap]] does that
already: a freed slot is the first one in the list of its span, and the next object comes from there if that is the span
in use. So the compiler does nothing for it. What it could still save is the work of the release and of the allocation.

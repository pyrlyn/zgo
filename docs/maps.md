---
title: Maps
tags:
  - zgo
  - spec
  - runtime
---

# Maps

A map is an object of the heap with the number of its entries, a random seed for the hashes and a reference to its groups.
[runtime/map/map.zig](../runtime/map/map.zig) has it, and the operations are calls of functions in there. The panics are those of
stock Go.

## Groups

The design is the one of Abseil and of stock Go, a "Swiss table":

- A group is one word and eight places for entries. An entry is a key and its element, side by side.
- The word has a byte for each place: 0 if it never had an entry, 1 if the entry is deleted, and otherwise seven bits of the hash
  with the highest bit set. So one comparison of a word finds the entries that can have the key.
- The other bits of the hash say with which group a search begins. It goes on with others until one has a place that never had an
  entry.
- The groups are one object, a power of two of them. If seven of eight places are used, all entries move to new groups: to twice
  as many, or to as many as before if half of the places or more had deleted entries.
- A map without entries has no groups, and one with up to eight entries has one group.

Three kinds of keys have code of their own: those of 4 and of 8 bytes that are compared by their bytes, and strings. The others
use [[arc#Descriptors|the functions of their type]].

Unlike in stock Go, there is one table for the whole map. Stock Go splits large maps into tables of 1024 places, so that none of its
writes moves more than one of them. Here one write in a while moves all entries, which [[#Cost|takes longer]] the more there are.
Keys and elements of any size are inside of the groups, while stock Go has pointers to those of more than 128 bytes.

## References

- The compiler makes a descriptor for the groups of each map type: a struct with the word and eight entries, whose bitmap has the references of
  all of them. Places without an entry are zero. So when the last reference to the groups goes, those of all keys and elements do too,
  as for every other object.
- A write gets the address of the element from `zgo_map_put`, which adds the references of a new key. Then it stores the element there, and that
  [[mir#Memory|releases the old one]]. Deleting releases both, and a read adds the references of what it finds.
- Entries that move to new groups take their references along.

## Loops

A loop has an object with its state, which [[mir#Objects in the frame|gets into the frame]]. It begins at a random place.

- It keeps the groups that the map had at its start, and their places say what comes next. So no entry comes twice, and each that is there all
  the time comes once.
- If the map has other groups now, the loop looks up each key again. An entry that is gone does not come, and the others have their new
  elements.
- A NaN is not equal to itself, so that nothing can find or delete it. It comes unless the map was cleared.
- If the loop has the old groups, a write copies the entries instead of moving them, and adds their references.

## Use by several goroutines

Programs must not write to a map while others use it. As in stock Go, a flag finds some of these mistakes, and the program ends with
`fatal error: concurrent map writes`, or the text for a read or a loop.

## Functions

`reflect` and `maps` can use these, too. The type of a map has the one of its groups in its [[arc#Descriptors|reflection data]].

| Function | What it does |
| --- | --- |
| `zgo_make_map(groups, hint)` | a map, with room for `hint` entries if that is possible |
| `zgo_map_find(groups, map, key)` | the address of the element, or null |
| `zgo_map_put(map, key)` | the address of the element, which is zero for a new entry |
| `zgo_map_delete(groups, map, key)`, `zgo_map_clear(map)`, `zgo_map_len(map)` | the builtins |
| `zgo_map_range(map, state)`, `zgo_map_next(map, state)` | start a loop, and give the addresses of the next key and element |
| `zgo_map_clone(map)` | a map with the same entries, for `maps.Clone` |

## Cost

[test/bench/maps](../test/bench/maps) measures nanoseconds of processor time for each operation, with a runtime that was built with `ReleaseFast`.
The keys are of type `int` if nothing else is there.

| Workload | zgo | Go |
| --- | --- | --- |
| read, 8 entries | 4.0 | 4.1 |
| read, 1000 entries | 4.5 | 6.1 |
| read, 1000000 entries | 21.0 | 30.8 |
| read a missing key, 1000 entries | 4.5 | 6.5 |
| read with a string, 1000 entries | 10.0 | 9.4 |
| insert up to 1000 entries | 23.0 | 46.2 |
| insert up to 1000000 entries | 33.1 | 51.3 |
| insert up to 1000 entries, with a hint | 5.6 | 8.0 |
| `m[k]++`, 1000 entries | 7.1 | 5.4 |
| delete and insert, 1000 entries | 31.2 | 38.7 |
| replace an element with a new object, 1000 entries | 13.0 | 9.0 |
| loop over 8 entries | 3.9 | 4.3 |
| loop over 1000 entries | 5.8 | 6.3 |
| loop over 1000000 entries | 8.2 | 6.7 |

Each is the best of five runs on a Mac with an M3 Max, on 1 January 2027, while it did other work. Stock Go looks for the key only once in `m[k]++`, and zgo
twice.

The write that makes a map grow from 917,504 entries took about 10 ms, for keys and elements of type `int`: 80 million instructions more than the same program needs without this entry.

## Tests

- [map.zig](../runtime/map/map.zig) compares random operations with a simple map, also those in the middle of a loop, and counts the objects that are
  left after each step.
- [test/run/maps.go](../test/run/maps.go) and the programs beside it compare results, loops and panics with stock Go, for many types of keys and elements. They also
  run with the checks of `-rcdebug` and of leaks.

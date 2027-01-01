// The workloads of workloads.zig on the stock Go runtime.
//
//	main <workload> <variant> <a> <b>
//
// prints the same fields as `arc-cost one`.
package main

import (
	"fmt"
	"os"
	"runtime"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type random uint64

func (r *random) next() uint64 {
	x := uint64(*r)
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	*r = random(x)
	return x
}

type node struct{ left, right *node }

func makeTree(depth int) *node {
	n := &node{}
	if depth > 0 {
		n.left = makeTree(depth - 1)
		n.right = makeTree(depth - 1)
	}
	return n
}

func countTree(n *node) uint64 {
	count := uint64(1)
	if n.left != nil {
		count += countTree(n.left)
	}
	if n.right != nil {
		count += countTree(n.right)
	}
	return count
}

func trees(maxDepth int) uint64 {
	long := makeTree(maxDepth)
	var sum uint64
	for depth := 4; depth <= maxDepth; depth += 2 {
		for range 1 << (maxDepth - depth + 4) {
			sum += countTree(makeTree(depth))
		}
	}
	return sum + countTree(long)
}

type link struct {
	next  *link
	value uint64
}

func makeList(n int) *link {
	var head *link
	for i := range n {
		head = &link{head, uint64(i)}
	}
	return head
}

//go:noinline
func sumList(head *link) uint64 {
	var sum uint64
	for l := head; l != nil; l = l.next {
		sum += l.value
	}
	return sum
}

type item struct{ key uint64 }

func sortItems(items []*item) {
	for len(items) > 12 {
		pivot := items[(len(items)-1)/2].key
		i, j := 0, len(items)-1
		for {
			for items[i].key < pivot {
				i++
			}
			for items[j].key > pivot {
				j--
			}
			if i >= j {
				break
			}
			items[i], items[j] = items[j], items[i]
			i++
			j--
		}
		sortItems(items[:j+1])
		items = items[j+1:]
	}
	for i := 1; i < len(items); i++ {
		it := items[i]
		j := i
		for ; j > 0 && it.key < items[j-1].key; j-- {
			items[j] = items[j-1]
		}
		items[j] = it
	}
}

func sortedSum(items []*item) uint64 {
	var sum uint64
	for i, it := range items {
		if i > 0 && items[i-1].key > it.key {
			panic("not sorted")
		}
		sum += it.key * uint64(i+1)
	}
	return sum
}

// table is the map of workloads.zig.
type table struct {
	keys   []uint64
	values []*item
	len    int
}

func newTable(capacity int) *table {
	return &table{keys: make([]uint64, capacity), values: make([]*item, capacity)}
}

func (t *table) home(key uint64) int {
	return int(key*0x9E3779B97F4A7C15>>32) & (len(t.keys) - 1)
}

func (t *table) slotOf(key uint64) int {
	i := t.home(key)
	for t.keys[i] != key && t.keys[i] != 0 {
		i = (i + 1) & (len(t.keys) - 1)
	}
	return i
}

func (t *table) get(key uint64) *item { return t.values[t.slotOf(key)] }

func (t *table) put(key uint64, value *item) {
	if t.len*4 >= len(t.keys)*3 {
		bigger := newTable(len(t.keys) * 2)
		for i, key := range t.keys {
			if key != 0 {
				slot := bigger.slotOf(key)
				bigger.keys[slot] = key
				bigger.values[slot] = t.values[i]
			}
		}
		t.keys, t.values = bigger.keys, bigger.values
	}
	i := t.slotOf(key)
	t.values[i] = value
	if t.keys[i] != key {
		t.keys[i] = key
		t.len++
	}
}

func (t *table) remove(key uint64) {
	mask := len(t.keys) - 1
	hole := t.slotOf(key)
	if t.keys[hole] == 0 {
		return
	}
	for i := hole; ; {
		i = (i + 1) & mask
		moved := t.keys[i]
		if moved == 0 {
			break
		}
		if (i-t.home(moved))&mask < (i-hole)&mask {
			continue
		}
		t.keys[hole] = moved
		t.values[hole] = t.values[i]
		hole = i
	}
	t.keys[hole] = 0
	t.values[hole] = nil
	t.len--
}

func maps(keys, operations int) uint64 {
	t := newTable(16)
	r := random(0x9E3779B97F4A7C15)
	var sum uint64
	for range operations {
		bits := r.next()
		key := (bits>>8)%uint64(keys) + 1
		switch bits & 7 {
		case 0:
			t.remove(key)
		case 1, 2:
			t.put(key, &item{key})
		default:
			if it := t.get(key); it != nil {
				sum += it.key
				it.key++
			}
		}
	}
	return sum + uint64(t.len)
}

func builtinMaps(keys, operations int) uint64 {
	m := map[uint64]*item{}
	r := random(0x9E3779B97F4A7C15)
	var sum uint64
	for range operations {
		bits := r.next()
		key := (bits>>8)%uint64(keys) + 1
		switch bits & 7 {
		case 0:
			delete(m, key)
		case 1, 2:
			m[key] = &item{key}
		default:
			if it := m[key]; it != nil {
				sum += it.key
				it.key++
			}
		}
	}
	return sum + uint64(len(m))
}

type block struct{ words [64]uint64 }

func shared(threads, iterations int, whole bool, started func()) uint64 {
	b := &block{}
	for i := range b.words {
		b.words[i] = uint64(i)
	}
	var published atomic.Pointer[block]
	published.Store(b)
	var total atomic.Uint64
	var ready atomic.Int64
	var start atomic.Bool
	var done sync.WaitGroup
	for range threads {
		done.Go(func() {
			ready.Add(1)
			for !start.Load() {
			}
			var sum uint64
			for i := range iterations {
				b := published.Load()
				if whole {
					for j := range b.words {
						sum += atomic.LoadUint64(&b.words[j])
					}
				} else {
					sum += atomic.LoadUint64(&b.words[i%64])
				}
			}
			total.Add(sum)
		})
	}
	for ready.Load() != int64(threads) {
		runtime.Gosched()
	}
	started()
	start.Store(true)
	done.Wait()
	return total.Load()
}

func usage() (cpu time.Duration, peak int64) {
	var u syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &u); err != nil {
		panic(err)
	}
	peak = int64(u.Maxrss)
	if runtime.GOOS == "linux" {
		peak *= 1024
	}
	return time.Duration(u.Utime.Nano() + u.Stime.Nano()), peak
}

// replace and pass are the workloads of objects.zig.
func replace(live, maxWords, operations int) uint64 {
	objects := make([]*uint64, live)
	r := random(1)
	var sum uint64
	for range operations {
		number := r.next()
		place := &objects[(number>>32)*uint64(live)>>32]
		if *place != nil {
			sum += **place
		}
		object := make([]uint64, 1+(number&0xffff)*uint64(maxWords)>>16)
		object[0] = number
		*place = &object[0]
	}
	return sum
}

type ring struct {
	places [1024]*uint64
	put    atomic.Uint64
	_      [128]byte
	got    atomic.Uint64
	_      [128]byte
}

func (r *ring) produce(count uint64) {
	numbers := random(1)
	for i := range count {
		number := numbers.next()
		object := make([]uint64, 1+number&7)
		object[0] = number
		for r.got.Load()+uint64(len(r.places)) == i {
			runtime.Gosched()
		}
		r.places[i%uint64(len(r.places))] = &object[0]
		r.put.Store(i + 1)
	}
}

func (r *ring) consume(count uint64) uint64 {
	var sum uint64
	for i := range count {
		for r.put.Load() == i {
			runtime.Gosched()
		}
		place := &r.places[i%uint64(len(r.places))]
		sum += **place
		*place = nil
		r.got.Store(i + 1)
	}
	return sum
}

func pass(pairs, objects int) uint64 {
	var group sync.WaitGroup
	var total atomic.Uint64
	for range pairs {
		r := &ring{}
		group.Go(func() { r.produce(uint64(objects)) })
		group.Go(func() { total.Add(r.consume(uint64(objects))) })
	}
	group.Wait()
	return total.Load()
}

func main() {
	if len(os.Args) != 5 {
		fmt.Fprintln(os.Stderr, "usage: main <workload> <variant> <a> <b>")
		os.Exit(2)
	}
	workload, variant := os.Args[1], os.Args[2]
	a, errA := strconv.Atoi(os.Args[3])
	b, errB := strconv.Atoi(os.Args[4])
	if errA != nil || errB != nil {
		fmt.Fprintln(os.Stderr, "a and b must be numbers")
		os.Exit(2)
	}
	if variant == "go-1p" {
		runtime.GOMAXPROCS(1)
	}

	var begin time.Time
	var cpu time.Duration
	started := func() {
		cpu, _ = usage()
		begin = time.Now()
	}
	var sum uint64
	var stop func() uint64
	switch workload {
	case "trees":
		started()
		sum = trees(a)
	case "list":
		head := makeList(a)
		started()
		for range b {
			sum += sumList(head)
		}
	case "sort":
		items := make([]*item, a)
		for i := range items {
			items[i] = &item{}
		}
		r := random(1)
		started()
		for range b {
			for _, it := range items {
				it.key = r.next()
			}
			sortItems(items)
		}
		stop = func() uint64 { return sortedSum(items) }
	case "map":
		started()
		if variant == "go-builtin" {
			sum = builtinMaps(a, b)
		} else {
			sum = maps(a, b)
		}
	case "objects":
		started()
		sum = replace(a, 64, b)
	case "large":
		started()
		sum = replace(a, 1<<17, b)
	case "pass":
		started()
		sum = pass(a, b)
	case "shared", "shared-block":
		sum = shared(a, b, workload == "shared-block", started)
	default:
		fmt.Fprintf(os.Stderr, "unknown workload %q\n", workload)
		os.Exit(2)
	}
	wall := time.Since(begin)
	cpuEnd, peak := usage()
	if stop != nil {
		sum = stop()
	}
	fmt.Printf("%d\t%d\t%d\t%d\n", sum, wall.Nanoseconds(), (cpuEnd - cpu).Nanoseconds(), peak)
}

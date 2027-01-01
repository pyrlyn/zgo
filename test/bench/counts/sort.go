// Sorts pointers and strings in place.
package main

type item struct {
	key  int
	name string
}

func sort(all []*item) {
	if len(all) < 2 {
		return
	}
	pivot := all[len(all)/2]
	i, j := 0, len(all)-1
	for i <= j {
		for all[i].key < pivot.key {
			i++
		}
		for all[j].key > pivot.key {
			j--
		}
		if i <= j {
			all[i], all[j] = all[j], all[i]
			i++
			j--
		}
	}
	sort(all[:j+1])
	sort(all[i:])
}

func insert(names []string) {
	for i := 1; i < len(names); i++ {
		name := names[i]
		j := i
		for j > 0 && names[j-1] > name {
			names[j] = names[j-1]
			j--
		}
		names[j] = name
	}
}

func main() {
	all := make([]*item, 1000)
	x := 12345
	for i := range all {
		x = (x*1103515245 + 12345) & 0x7fffffff
		all[i] = &item{x, "item" + string(rune('a'+x%26))}
	}
	sort(all)
	names := make([]string, 100)
	for i := range names {
		names[i] = all[i*7].name
	}
	insert(names)
	println(all[0].key, all[999].key, names[0], names[99])
}

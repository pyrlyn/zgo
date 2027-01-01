// Moves entries of a doubly linked list to its front, and replaces the last one.
package main

type entry struct {
	key          int
	value        string
	newer, older *entry
}

type cache struct {
	table          [64]*entry
	newest, oldest *entry
	size           int
}

func (c *cache) remove(e *entry) {
	if e.newer != nil {
		e.newer.older = e.older
	} else {
		c.newest = e.older
	}
	if e.older != nil {
		e.older.newer = e.newer
	} else {
		c.oldest = e.newer
	}
	e.newer, e.older = nil, nil
}

func (c *cache) add(e *entry) {
	e.older = c.newest
	if c.newest != nil {
		c.newest.newer = e
	} else {
		c.oldest = e
	}
	c.newest = e
}

func (c *cache) get(key int) string {
	if e := c.table[key]; e != nil {
		c.remove(e)
		c.add(e)
		return e.value
	}
	if c.size == 16 {
		last := c.oldest
		c.remove(last)
		c.table[last.key] = nil
	} else {
		c.size++
	}
	e := &entry{key: key, value: "value" + string(rune('0'+key%10))}
	c.table[key] = e
	c.add(e)
	return e.value
}

func main() {
	c := &cache{}
	n, x := 0, 7
	for range 2000 {
		x = (x*1103515245 + 12345) & 0x7fffffff
		n += len(c.get(x >> 8 % 64 & 63))
	}
	println(n, c.size)
	for c.oldest != nil {
		c.remove(c.oldest)
	}
}

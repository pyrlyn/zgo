// Inserts into a search tree with rotations, and looks keys up.
package main

type tree struct {
	key, priority int
	left, right   *tree
}

func insert(t *tree, key, priority int) *tree {
	if t == nil {
		return &tree{key: key, priority: priority}
	}
	if key < t.key {
		t.left = insert(t.left, key, priority)
		if t.left.priority > t.priority {
			l := t.left
			t.left = l.right
			l.right = t
			return l
		}
	} else if key > t.key {
		t.right = insert(t.right, key, priority)
		if t.right.priority > t.priority {
			r := t.right
			t.right = r.left
			r.left = t
			return r
		}
	}
	return t
}

func (t *tree) find(key int) *tree {
	for t != nil && t.key != key {
		if key < t.key {
			t = t.left
		} else {
			t = t.right
		}
	}
	return t
}

func main() {
	var root *tree
	x := 1
	for range 1000 {
		x = (x*1103515245 + 12345) & 0x7fffffff
		root = insert(root, x%5000, x/5000)
	}
	found := 0
	for key := range 5000 {
		if root.find(key) != nil {
			found++
		}
	}
	println(found)
}

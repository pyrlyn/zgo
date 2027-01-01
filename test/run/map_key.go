// exit: 2
// stderr

// A key whose dynamic type cannot be compared is an error, also in an empty map.
package main

type list struct{ items []int }

func has(m map[any]int, key any) (ok bool) {
	defer func() {
		if e := recover(); e != nil {
			println(e.(error).Error())
		}
	}()
	_, ok = m[key]
	return ok
}

func main() {
	println(has(nil, 1), has(nil, []int{1}), has(map[any]int{}, list{}), has(map[any]int{1: 1}, [1]any{func() {}}))
	m := map[any]int{}
	m[list{}] = 1
}

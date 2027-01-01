// Package reflect has the function of Go's package reflect that the tests use, for their types.
package reflect

// DeepEqual compares values with the methods or the types that the tests have.
func DeepEqual(a, b any) bool {
	switch a := a.(type) {
	case []string:
		return equal(a, b)
	case []int:
		return equal(a, b)
	case []byte:
		return equal(a, b)
	case []rune:
		return equal(a, b)
	case []error:
		b, ok := b.([]error)
		if !ok || len(a) != len(b) {
			return false
		}
		for i := range a {
			if !DeepEqual(a[i], b[i]) {
				return false
			}
		}
		return true
	case error:
		b, ok := b.(error)
		return ok && a.Error() == b.Error()
	}
	return a == b
}

func equal[E comparable](a []E, other any) bool {
	b, ok := other.([]E)
	if !ok || len(a) != len(b) || (a == nil) != (b == nil) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

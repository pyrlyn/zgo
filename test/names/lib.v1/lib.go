// Package lib has a dot in the last element of its path.
package lib

// Function calls show in functions of this package.
func Function(show func()) {
	show()
	func() { show() }()
	Type[int]{}.Method(show)
}

// Type is generic.
type Type[P any] struct{ _ P }

// Method calls show.
func (Type[P]) Method(show func()) { show() }

package shapes

type Shape interface{ Area() int }

type Square struct{ Sides []int }

// Area panics if there are not two sides.
func (s *Square) Area() int {
	return Apply(s.side, 0) *
		Apply(s.side, 1)
}

func (s *Square) side(i int) int { return s.Sides[i] }

func Apply[T any](f func(int) T, i int) T {
	return f(i)
}

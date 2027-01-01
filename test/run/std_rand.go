// stderr

// Packages math/rand give the same numbers for a seed as stock Go, and others without one.
package main

import (
	"math/rand"
	randv2 "math/rand/v2"
)

func main() {
	r := rand.New(rand.NewSource(7))
	println(r.Int63(), r.Intn(1000), r.Uint32(), r.Float64(), r.NormFloat64(), r.ExpFloat64())
	for _, i := range r.Perm(6) {
		print(i, " ")
	}
	println()

	pcg := randv2.New(randv2.NewPCG(1, 2))
	println(pcg.Uint64(), pcg.IntN(1000), pcg.Float64(), pcg.NormFloat64())
	chacha := randv2.New(randv2.NewChaCha8([32]byte([]byte("a seed that has 32 bytes for it."))))
	var sum uint64
	for range 1000 {
		sum = sum*31 + chacha.Uint64()
	}
	println(sum, chacha.Uint32N(50))

	first, firstV2 := rand.Int63(), randv2.Uint64()
	println(first != rand.Int63(), firstV2 != randv2.Uint64())
	n, total := 0, 1000
	for range total {
		if x := rand.Intn(10); x < 0 || x > 9 || randv2.N(10) > 9 {
			n++
		}
	}
	println(n)
}

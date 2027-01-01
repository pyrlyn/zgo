// Package testenv says what Go's package internal/testenv says about a normal build.
package testenv

import "zgotest/testing"

// Builder is the name of a builder of the Go project.
func Builder() string { return "" }

// OptimizationOff says whether the compiler does not optimize.
func OptimizationOff() bool { return false }

// SkipIfOptimizationOff skips a test in that case.
func SkipIfOptimizationOff(testing.TB) {}

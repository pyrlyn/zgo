// Package asan stands for the packages internal/asan, internal/msan and internal/race. Tests do
// not count allocations if one of these is enabled, as zgo makes others than gc.
package asan

// Enabled is true for that reason.
const Enabled = true

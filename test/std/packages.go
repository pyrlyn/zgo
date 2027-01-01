package main

// A testedPackage is a package whose tests become a program.
type testedPackage struct {
	path string
	// excluded has the tests that do not run, and why.
	excluded map[string]string
	// excludedFiles has the files of tests that are left out, and why.
	excludedFiles map[string]string
	// isCyclic says that the tests leave cycles of references.
	isCyclic bool
}

var packages = []testedPackage{
	{path: "errors", excluded: map[string]string{
		"TestAs": "sets values with package reflect",
	}},
	{path: "math"},
	{path: "math/bits"},
	{path: "math/cmplx"},
	{path: "unicode", excluded: map[string]string{
		"TestCalibrate": "measures the time of a search, and only if it is asked to",
	}},
	{path: "unicode/utf8"},
	{path: "unicode/utf16"},
	{path: "strings"},
	{path: "bytes", excludedFiles: map[string]string{
		"boundary_test.go": "only for Linux, and needs package syscall, which has no code yet",
	}},
	{path: "strconv"},
	{path: "sort"},
	{path: "slices"},
	{path: "maps"},
	{path: "cmp"},
	{path: "container/heap"},
	{path: "container/list", isCyclic: true},
	{path: "container/ring", isCyclic: true},
}

// Package greet is imported by the main package.
package greet

import "os"

var name = load()

func load() string {
	os.Stdout.WriteString("greet: variables\n")
	return "gopher"
}

func init() {
	os.Stdout.WriteString("greet: init\n")
}

// Hello greets the name that the package initialized.
func Hello() {
	os.Stdout.WriteString("hello, " + name + "\n")
}

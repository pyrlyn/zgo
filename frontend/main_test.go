package main

import (
	"bytes"
	"os"
	"runtime"
	"testing"
)

func TestRun(t *testing.T) {
	t.Chdir(t.TempDir())
	for name, data := range map[string]string{
		"go.mod":       "module example.com/App\n\ngo 1.27\n",
		"main.go":      "package main\n\nfunc main() { println(value) }\n",
		"good.go":      "//go:build good\n\npackage main\n\nimport _ \"unicode/utf8\"\n\nconst value = 1\n",
		"main_test.go": "package main\n\nvar _ = undefined\n",
		"overlay.json": `{"Replace": {"main_test.go": ""}}`,
	} {
		if err := os.WriteFile(name, []byte(data), 0o666); err != nil {
			t.Fatal(err)
		}
	}

	tests := []struct {
		args           []string
		code           int
		stdout, stderr string
	}{
		{[]string{"version"}, 0, "zgo-front built with " + runtime.Version() + "\n", ""},
		{nil, 2, "", usage},
		{[]string{"version", "fmt"}, 2, "", usage},
		{[]string{"load", "-x"}, 2, "", "flag provided but not defined: -x\n" + usage},
		{[]string{"load"}, 1, "", "main.go:3:23: undefined: value\n"},
		{[]string{"load", "-tags", "other,good", "."}, 0, "", ""},
		{[]string{"load", "-tags=good", "-test"}, 1, "", "main_test.go:3:9: undefined: undefined\n"},
		{[]string{"load", "-tags=good", "-test", "-overlay=overlay.json"}, 0, "", ""},
		{[]string{"encode", "-tags=good"}, 2, "", usage},
		{[]string{"encode", "-test"}, 2, "", "flag provided but not defined: -test\n" + usage},
		{[]string{"encode", "-o=broken"}, 1, "", "main.go:3:23: undefined: value\n"},
		{[]string{"encode", "-o=out", "-tags=good", "-text"}, 0, "example.com/!app.gsir\n", ""},
	}
	for _, tt := range tests {
		var stdout, stderr bytes.Buffer
		if code := run(tt.args, &stdout, &stderr); code != tt.code {
			t.Errorf("run(%q) = %d, want %d", tt.args, code, tt.code)
		}
		if got := stdout.String(); got != tt.stdout {
			t.Errorf("run(%q) stdout = %q, want %q", tt.args, got, tt.stdout)
		}
		if got := stderr.String(); got != tt.stderr {
			t.Errorf("run(%q) stderr = %q, want %q", tt.args, got, tt.stderr)
		}
	}

	if _, err := os.Stat("broken"); err == nil {
		t.Error("encode wrote files for a program with an error")
	}
	for _, name := range []string{"out/example.com/!app.gsir", "out/unicode/utf8.gsir", "out/runtime.gsir"} {
		if data, err := os.ReadFile(name); err != nil || !bytes.HasPrefix(data, []byte("GSIR\x01")) {
			t.Errorf("%s starts with %.5q, error %v", name, data, err)
		}
	}
}

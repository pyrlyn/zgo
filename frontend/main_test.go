package main

import (
	"bytes"
	"runtime"
	"testing"
)

func TestRun(t *testing.T) {
	const usage = "usage: zgo-front version\n"
	tests := []struct {
		args           []string
		code           int
		stdout, stderr string
	}{
		{[]string{"version"}, 0, "zgo-front built with " + runtime.Version() + "\n", ""},
		{nil, 2, "", usage},
		{[]string{"load", "fmt"}, 2, "", usage},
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
}

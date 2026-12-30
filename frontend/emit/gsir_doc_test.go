package emit

import (
	"go/ast"
	"go/constant"
	"go/token"
	"go/types"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/tools/go/packages"
)

// TestSpecificationIsComplete checks that docs/gsir.md says what happens to
// everything that go/ssa can produce. After an update of x/tools or Go it
// names what is new.
func TestSpecificationIsComplete(t *testing.T) {
	data, err := os.ReadFile("../../docs/gsir.md")
	if err != nil {
		t.Fatal(err)
	}
	doc := string(data)
	want := func(kind, text string) {
		if !strings.Contains(doc, text) {
			t.Errorf("docs/gsir.md does not mention the %s %s", kind, text)
		}
	}

	pkgs, err := packages.Load(&packages.Config{
		Mode: packages.NeedTypes | packages.NeedSyntax | packages.NeedTypesInfo | packages.NeedImports | packages.NeedDeps,
	}, "golang.org/x/tools/go/ssa")
	if err != nil {
		t.Fatal(err)
	}
	if len(pkgs) != 1 || len(pkgs[0].Errors) > 0 {
		t.Fatalf("go/ssa does not load: %v", pkgs)
	}
	ssa := pkgs[0]
	scope := ssa.Types.Scope()
	face := func(name string) *types.Interface {
		return scope.Lookup(name).Type().Underlying().(*types.Interface)
	}
	instruction, value := face("Instruction"), face("Value")
	found := 0
	for _, name := range scope.Names() {
		object, ok := scope.Lookup(name).(*types.TypeName)
		if !ok || !object.Exported() || types.IsInterface(object.Type()) {
			continue
		}
		pointer := types.NewPointer(object.Type())
		if types.Implements(pointer, instruction) || types.Implements(pointer, value) {
			want("type", "`ssa."+name+"`")
			found++
		}
	}
	// A mistake in the search must not look like a complete document.
	if found < 40 {
		t.Errorf("found only %d instructions and values in go/ssa", found)
	}

	// The builtins of the language stand in the table or in the list below it.
	for _, builtins := range []struct {
		scope  *types.Scope
		prefix string
	}{{types.Universe, ""}, {types.Unsafe.Scope(), "unsafe."}} {
		for _, name := range builtins.scope.Names() {
			if _, ok := builtins.scope.Lookup(name).(*types.Builtin); !ok {
				continue
			}
			if builtins.prefix == "" && strings.Contains(doc, "| `"+name+"(") {
				continue
			}
			want("builtin", "`"+builtins.prefix+name+"`")
		}
	}

	// go/ssa has builtins of its own, which only its source names.
	own := map[string]bool{}
	for _, file := range ssa.Syntax {
		ast.Inspect(file, func(n ast.Node) bool {
			if lit, ok := n.(*ast.BasicLit); ok && lit.Kind == token.STRING {
				if s, err := strconv.Unquote(lit.Value); err == nil && strings.HasPrefix(s, "ssa:") {
					own[s] = true
				}
			}
			return true
		})
	}
	if len(own) < 2 {
		t.Errorf("found only the builtins %v in go/ssa", own)
	}
	for name := range own {
		want("builtin", "`"+name+"`")
	}

	for kind := constant.Unknown; kind <= constant.Complex; kind++ {
		want("constant kind", "`"+kind.String()+"`")
	}
}

// TestSpecificationCodes checks that no two instructions, types or builtins
// of docs/gsir.md have the same number.
func TestSpecificationCodes(t *testing.T) {
	data, err := os.ReadFile("../../docs/gsir.md")
	if err != nil {
		t.Fatal(err)
	}
	var codes []int
	for line := range strings.Lines(string(data)) {
		// Instructions have the go/ssa type in the third column.
		cells := strings.Split(line, "|")
		if len(cells) < 5 || !strings.Contains(cells[3], "`ssa.") {
			continue
		}
		numbers := strings.Split(strings.TrimSpace(cells[1]), ", ")
		if first, last, ok := strings.Cut(numbers[0], " to "); ok {
			from, err1 := strconv.Atoi(first)
			to, err2 := strconv.Atoi(last)
			if err1 != nil || err2 != nil {
				t.Fatalf("bad codes in %s", line)
			}
			numbers = nil
			for code := from; code <= to; code++ {
				numbers = append(numbers, strconv.Itoa(code))
			}
		}
		if names := strings.Count(cells[2], "`") / 2; len(numbers) > 1 && names != len(numbers) {
			t.Errorf("%d codes for %d instructions in %s", len(numbers), names, line)
		}
		for _, number := range numbers {
			code, err := strconv.Atoi(number)
			if err != nil {
				t.Fatalf("bad code in %s", line)
			}
			if code > 255 {
				t.Errorf("code %d does not fit into a byte", code)
			}
			codes = append(codes, code)
		}
	}
	if len(codes) < 50 {
		t.Errorf("found only %d codes", len(codes))
	}
	if !slices.IsSorted(codes) || len(slices.Compact(slices.Clone(codes))) != len(codes) {
		t.Errorf("the codes are not ascending: %v", codes)
	}
}

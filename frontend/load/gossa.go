package load

import (
	"go/ast"
	"go/constant"
	"go/token"
	"go/types"
	"strconv"

	"golang.org/x/tools/go/packages"
)

// prepare changes the syntax where go/ssa does not do what the specification
// says, and reports what go/ssa cannot build. docs/go-ssa-audit.md has the
// list.
func prepare(pkgs []*packages.Package) []Diagnostic {
	var diags []Diagnostic
	packages.Visit(pkgs, nil, func(pkg *packages.Package) {
		for _, file := range pkg.Syntax {
			for _, decl := range file.Decls {
				generic := false
				if decl, ok := decl.(*ast.FuncDecl); ok {
					sig := pkg.TypesInfo.Defs[decl.Name].Type().(*types.Signature)
					generic = sig.TypeParams().Len() > 0 || sig.RecvTypeParams().Len() > 0
				}
				ast.Inspect(decl, func(n ast.Node) bool {
					switch n := n.(type) {
					case *ast.RangeStmt:
						skipRangeOperand(pkg.TypesInfo, n)
					case *ast.SelectorExpr:
						if generic && isGenericMethodExpr(pkg.TypesInfo, n) {
							diags = append(diags, Diagnostic{
								pkg.Fset.Position(n.Sel.Pos()),
								"this expression of a generic method depends on type parameters, which is not supported yet; write a function that calls the method",
							})
						}
					}
					return true
				})
			}
		}
	})
	return diags
}

// skipRangeOperand turns the operand of a range over an array into the number
// of elements, if only that is needed and is a constant. The operand is not
// evaluated then: for i := range *p does not panic if p is nil.
func skipRangeOperand(info *types.Info, stmt *ast.RangeStmt) {
	t := info.TypeOf(stmt.X).Underlying()
	if p, ok := t.(*types.Pointer); ok {
		t = p.Elem().Underlying()
	}
	array, ok := t.(*types.Array)
	if !ok || stmt.Value != nil || calls(info, stmt.X) {
		return
	}
	n := array.Len()
	lit := &ast.BasicLit{ValuePos: stmt.X.Pos(), Kind: token.INT, Value: strconv.FormatInt(n, 10)}
	info.Types[lit] = types.TypeAndValue{Type: types.Typ[types.Int], Value: constant.MakeInt64(n)}
	stmt.X = lit
}

// calls reports whether an expression calls a function or receives from a
// channel, so that the length of its value is not a constant.
func calls(info *types.Info, x ast.Expr) bool {
	found := false
	ast.Inspect(x, func(n ast.Node) bool {
		switch n := n.(type) {
		case *ast.FuncLit:
			return false
		case *ast.CallExpr:
			found = found || info.Types[n].Value == nil && !info.Types[n.Fun].IsType()
		case *ast.UnaryExpr:
			found = found || n.Op == token.ARROW
		}
		return !found
	})
	return found
}

// isGenericMethodExpr reports whether an expression is T.m, where m has type
// parameters, and T has type arguments or is declared in a function. go/ssa
// panics if T depends on type parameters.
func isGenericMethodExpr(info *types.Info, sel *ast.SelectorExpr) bool {
	s := info.Selections[sel]
	if s == nil || s.Kind() != types.MethodExpr || s.Obj().Type().(*types.Signature).TypeParams().Len() == 0 {
		return false
	}
	t := types.Unalias(s.Recv())
	if p, ok := t.(*types.Pointer); ok {
		t = types.Unalias(p.Elem())
	}
	named, ok := t.(*types.Named)
	return !ok || named.TypeArgs().Len() > 0 || named.Obj().Parent() != named.Obj().Pkg().Scope()
}

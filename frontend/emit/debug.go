package emit

import (
	"go/ast"
	"go/token"
	"go/types"
	"slices"

	"golang.org/x/tools/go/ssa"
)

// debugRefs takes what go/ssa says about the variables of the source out of a
// function, so that everything else sees the same code as without it. The
// result has the references by the instruction that comes after them.
func (p *Program) debugRefs(fn *ssa.Function) map[ssa.Instruction][]*ssa.DebugRef {
	if refs, ok := p.refs[fn]; ok || !p.load.Debug {
		return refs
	}
	refs := make(map[ssa.Instruction][]*ssa.DebugRef)
	p.refs[fn] = refs // several packages can have the function
	// Only for a reference, "case <-c" has the value that it receives.
	unused := make(map[ast.Expr]bool)
	if fn.Syntax() != nil {
		ast.Inspect(fn.Syntax(), func(node ast.Node) bool {
			if clause, ok := node.(*ast.CommClause); ok {
				if receive, ok := clause.Comm.(*ast.ExprStmt); ok {
					unused[ast.Unparen(receive.X)] = true
				}
			}
			return true
		})
	}
	for _, block := range fn.Blocks {
		var found []*ssa.DebugRef
		instrs := block.Instrs[:0]
		for _, in := range block.Instrs {
			ref, ok := in.(*ssa.DebugRef)
			if !ok {
				if found != nil {
					refs[in] = found
					found = nil
				}
				instrs = append(instrs, in)
				continue
			}
			removeUser(ref.X, ref)
			// A select with one case is a receive without an Extract.
			if extract, ok := ref.X.(*ssa.Extract); ok && unused[ref.Expr] {
				removeUser(extract.Tuple, extract)
				instrs = slices.DeleteFunc(instrs, func(in ssa.Instruction) bool { return in == extract })
				continue
			}
			found = append(found, ref)
		}
		clear(block.Instrs[len(instrs):])
		block.Instrs = instrs
	}
	return refs
}

func removeUser(v ssa.Value, in ssa.Instruction) {
	if users := v.Referrers(); users != nil {
		*users = slices.DeleteFunc(*users, func(user ssa.Instruction) bool { return user == in })
	}
}

// variables knows the variables of a function while its body is encoded.
type variables struct {
	refs map[ssa.Instruction][]*ssa.DebugRef
	// By the position of the name in the declaration. The variable of a type
	// switch is another one in each case.
	all map[token.Pos][]*types.Var
	// Those that are in memory, and not in values.
	inMemory map[*types.Var]bool
	// What the block has said last.
	last map[*types.Var]ssa.Value
}

func (b *body) findVariables() {
	v := &b.variables
	v.refs = b.debugRefs(b.fn)
	v.all = make(map[token.Pos][]*types.Var)
	v.inMemory = make(map[*types.Var]bool)
	if !b.load.Debug {
		return
	}
	for _, param := range b.fn.Params {
		if obj, ok := param.Object().(*types.Var); ok {
			v.all[obj.Pos()] = append(v.all[obj.Pos()], obj)
		}
	}
	for _, block := range b.fn.Blocks {
		for _, in := range block.Instrs {
			for _, ref := range v.refs[in] {
				if obj := localVariable(ref); obj != nil && !slices.Contains(v.all[obj.Pos()], obj) {
					v.all[obj.Pos()] = append(v.all[obj.Pos()], obj)
				}
			}
		}
	}
	for _, free := range b.fn.FreeVars {
		v.inMemory[b.variableAt(free)] = true
	}
	for _, block := range b.fn.Blocks {
		for _, in := range block.Instrs {
			if alloc, ok := in.(*ssa.Alloc); ok {
				v.inMemory[b.variableAt(alloc)] = true
			}
		}
	}
}

// localVariable returns the variable of a function that the reference names, or nil.
func localVariable(ref *ssa.DebugRef) *types.Var {
	obj, ok := ref.Object().(*types.Var)
	if !ok || obj.IsField() || obj.Pkg() != nil && obj.Parent() == obj.Pkg().Scope() {
		return nil
	}
	return obj
}

// variableAt returns the variable that a free variable or an Alloc is, or nil.
func (b *body) variableAt(address ssa.Value) *types.Var {
	name := address.Name()
	if alloc, ok := address.(*ssa.Alloc); ok {
		name = alloc.Comment
	}
	all := b.variables.all[address.Pos()]
	// Others can have the position too, such as the value of a composite literal.
	if len(all) == 0 || all[0].Name() != name {
		return nil
	}
	elem := address.Type().Underlying().(*types.Pointer).Elem()
	return all[max(0, slices.IndexFunc(all, func(obj *types.Var) bool { return types.Identical(obj.Type(), elem) }))]
}

// debugStart returns what debuggers have to know at the start of the function.
func (b *body) debugStart() []Instruction {
	var list []Instruction
	for _, param := range b.fn.Params {
		if obj, ok := param.Object().(*types.Var); ok {
			list = b.debugValue(list, obj, param, token.NoPos)
		}
	}
	for _, free := range b.fn.FreeVars {
		list = b.debugAddress(list, free)
	}
	return list
}

// debugBefore returns what they have to know before the instruction.
func (b *body) debugBefore(in ssa.Instruction) []Instruction {
	var list []Instruction
	for _, ref := range b.variables.refs[in] {
		if obj := localVariable(ref); obj != nil && !ref.IsAddr {
			list = b.debugValue(list, obj, ref.X, ref.Pos())
		}
	}
	return list
}

func (b *body) debugValue(list []Instruction, obj *types.Var, v ssa.Value, pos token.Pos) []Instruction {
	if b.variables.inMemory[obj] || b.variables.last[obj] == v {
		return list
	}
	b.variables.last[obj] = v
	if in, ok := v.(ssa.Instruction); ok && b.dropped[in] && b.values[v] == 0 {
		return list // only for the argument of unsafe.Sizeof
	}
	return b.debug(list, opDebugRef, obj, v, pos)
}

// debugAddress is for a free variable or an Alloc, which can be a variable.
func (b *body) debugAddress(list []Instruction, address ssa.Value) []Instruction {
	obj := b.variableAt(address)
	if obj == nil {
		return list
	}
	return b.debug(list, opDebugAddr, obj, address, token.NoPos)
}

func (b *body) debug(list []Instruction, op Op, obj *types.Var, v ssa.Value, pos token.Pos) []Instruction {
	if obj.Name() == "" || obj.Name() == "_" {
		return list
	}
	from, to := b.scope(obj)
	return append(list, Instruction{
		Op:   op,
		Pos:  b.position(pos),
		Args: []Operand{b.operand(v, pos)},
		Name: obj.Name(),
		Decl: b.position(obj.Pos()),
		From: b.position(from),
		To:   b.position(to),
	})
}

// scope returns where the variable can be seen, or no positions if that is in
// the whole function.
func (b *body) scope(obj *types.Var) (from, to token.Pos) {
	var node ast.Node
	switch syntax := b.fn.Syntax().(type) {
	case *ast.FuncDecl:
		node = syntax.Body
	case *ast.FuncLit:
		node = syntax.Body
	case *ast.RangeStmt:
		node = syntax.Body
	}
	scope := obj.Parent()
	if scope == nil || !scope.Pos().IsValid() || node == nil || scope.Pos() <= node.Pos() && node.End() <= scope.End() {
		return token.NoPos, token.NoPos
	}
	return scope.Pos(), scope.End()
}

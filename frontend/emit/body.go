package emit

import (
	"cmp"
	"go/ast"
	"go/constant"
	"go/token"
	"go/types"
	"slices"

	"golang.org/x/tools/go/ssa"
)

var binaryOps = map[token.Token]Op{
	token.ADD: opAdd, token.SUB: opSub, token.MUL: opMul, token.QUO: opQuo, token.REM: opRem,
	token.AND: opAnd, token.OR: opOr, token.XOR: opXor, token.AND_NOT: opAndNot, token.SHL: opShl, token.SHR: opShr,
	token.EQL: opEql, token.NEQ: opNeq, token.LSS: opLss, token.LEQ: opLeq, token.GTR: opGtr, token.GEQ: opGeq,
}

var unaryOps = map[token.Token]Op{
	token.MUL: opLoad, token.NOT: opNot, token.SUB: opNeg, token.XOR: opCom, token.ARROW: opRecv,
}

// builtinNames has the names of go/ssa that differ from those in GSIR.
var builtinNames = map[string]string{
	"Add": "add", "Slice": "slicefrom", "SliceData": "slicedata", "String": "stringfrom", "StringData": "stringdata",
	"ssa:wrapnilchk": "wrapnilchk", "ssa:deferstack": "deferstack",
}

// maxLocalSize is the size in bytes of the largest variable on the stack. The smallest
// stack is four times as large.
const maxLocalSize = 16 << 10

// body encodes the blocks of a function.
func (e *encoder) body(fn *ssa.Function) {
	outer := fn
	for outer.Parent() != nil {
		outer = outer.Parent()
	}
	e.typeArgs = outer.TypeArgs()
	b := body{encoder: e, fn: fn, values: make(map[ssa.Value]Operand)}

	// Number the values first, because a phi uses later ones.
	n := 0
	number := func(v ssa.Value) {
		b.values[v] = operand(operandLocal, n)
		n++
	}
	for _, v := range fn.Params {
		number(v)
	}
	for _, v := range fn.FreeVars {
		number(v)
	}
	b.findVariables()
	b.findSizes()
	b.findRangePanics()
	b.dropNilChecks()
	stack, runs := false, false
	for _, block := range fn.Blocks {
		for _, in := range block.Instrs {
			if _, ok := in.(*ssa.RunDefers); ok {
				runs = true
			}
			v, ok := in.(ssa.Value)
			if !ok || b.dropped[in] {
				continue
			}
			if builtinOf(in) == "ssa:deferstack" {
				stack = true
			}
			if t, ok := v.Type().(*types.Tuple); !ok || t.Len() > 0 {
				number(v)
			}
			if loopParam(in) != nil {
				number(v) // of the changetype
			}
		}
	}

	blocks := make([][]Instruction, len(fn.Blocks))
	for i, block := range fn.Blocks {
		at := -1
		if stack && !runs && block != fn.Recover {
			at = lostRunDefers(block)
		}
		b.variables.last = make(map[*types.Var]ssa.Value)
		if i == 0 && b.load.Debug && fn.Syntax() != nil {
			blocks[i] = b.debugStart()
		}
		for j, in := range block.Instrs {
			if j == at {
				blocks[i] = append(blocks[i], Instruction{Op: opRunDefers, Pos: b.position(returnPos(block))})
			}
			if block != fn.Recover {
				blocks[i] = append(blocks[i], b.debugBefore(in)...)
			}
			if b.dropped[in] {
				continue
			}
			if jump := b.loopStates[block]; jump != nil && j == 0 {
				blocks[i] = append(blocks[i], Instruction{
					Op:   opStore,
					Args: []Operand{b.operand(jump, token.NoPos), operand(operandConstant, b.constantOf(typeInt, constant.MakeInt64(loopExited), token.NoPos))},
				})
			}
			blocks[i] = append(blocks[i], b.instruction(in))
			if alloc, ok := in.(*ssa.Alloc); ok {
				blocks[i] = b.debugAddress(blocks[i], alloc)
			}
			if t := loopParam(in); t != nil {
				_, changed := b.values[in.(ssa.Value)].split()
				blocks[i] = append(blocks[i], Instruction{
					Op:   opChangeType,
					Pos:  b.position(in.Pos()),
					Type: b.typ(t),
					Args: []Operand{operand(operandLocal, changed-1)},
				})
			}
		}
	}
	entry := &e.file.Functions[e.functions[fn]]
	entry.Blocks = blocks
	if fn.Recover != nil {
		entry.Recover = fn.Recover.Index
	}
}

// lostRunDefers returns where a block has to run deferred calls, or -1.
// go/ssa removes RunDefers from a function that only defers in the bodies of
// range-over-func loops (issue 9). They come before the loads of the results,
// which have no position.
func lostRunDefers(block *ssa.BasicBlock) int {
	at := len(block.Instrs) - 1
	if _, ok := block.Instrs[at].(*ssa.Return); !ok {
		return -1
	}
	for ; at > 0; at-- {
		load, ok := block.Instrs[at-1].(*ssa.UnOp)
		if !ok || load.Op != token.MUL || load.Pos().IsValid() {
			break
		}
	}
	return at
}

// loopParam returns the type that the body of a range-over-func loop has to be
// converted to, or nil. The parameter of the function that the loop calls can
// be a named type, and go/ssa passes the body without a conversion.
func loopParam(in ssa.Instruction) types.Type {
	body, ok := in.(*ssa.MakeClosure)
	if !ok || body.Fn.(*ssa.Function).Synthetic != rangeYield {
		return nil
	}
	for _, user := range *body.Referrers() {
		if call, ok := user.(*ssa.Call); ok {
			if t := call.Call.Signature().Params().At(0).Type(); !types.Identical(t, body.Type()) {
				return t
			}
		}
	}
	return nil
}

// builtinOf returns the name of the builtin that an instruction calls, or "".
func builtinOf(in ssa.Instruction) string {
	if call, ok := in.(*ssa.Call); ok {
		if v, ok := call.Call.Value.(*ssa.Builtin); ok {
			return v.Name()
		}
	}
	return ""
}

type body struct {
	*encoder
	fn      *ssa.Function
	values  map[ssa.Value]Operand
	dropped map[ssa.Instruction]bool
	// By the panic, what panicrange says.
	rangePanics map[*ssa.Panic]ssa.Value
	// By the block after a range-over-func loop that runs if the body did not
	// panic, the variable with the state of the loop.
	loopStates map[*ssa.BasicBlock]ssa.Value
	variables  variables
}

// rangeYield is what go/ssa says about the body of a range-over-func loop.
const rangeYield = "range-over-func yield"

// loopExited is the state of a range-over-func loop after the call of the
// iterator, for go/ssa too, but only if the loop has no early exit.
const loopExited = -2

// findRangePanics finds the two panics that go/ssa adds to a range-over-func
// loop. They have its own strings, and gc has other texts and runtime errors.
func (b *body) findRangePanics() {
	b.rangePanics = make(map[*ssa.Panic]ssa.Value)
	b.loopStates = make(map[*ssa.BasicBlock]ssa.Value)
	for _, block := range b.fn.Blocks {
		p, ok := block.Instrs[len(block.Instrs)-1].(*ssa.Panic)
		if !ok || p.Pos().IsValid() {
			continue
		}
		x, ok := p.X.(*ssa.MakeInterface)
		if !ok {
			continue
		}
		text, ok := x.X.(*ssa.Const)
		if !ok || text.Value == nil || text.Value.Kind() != constant.String {
			continue
		}
		// Others are those of a select without a case to continue with.
		reason := constant.StringVal(text.Value)
		isEarly := reason == "yield function called after range loop exit"
		if !isEarly && reason != "iterator call did not preserve panic" {
			continue
		}
		b.dropped[x] = true
		// The block before compares the state.
		before := block.Preds[0]
		state := before.Instrs[len(before.Instrs)-1].(*ssa.If).Cond.(*ssa.BinOp).X
		if isEarly {
			b.rangePanics[p] = state
		} else {
			b.rangePanics[p] = ssa.NewConst(constant.MakeInt64(0), types.Typ[types.Int])
			b.loopStates[before.Succs[1]] = state.(*ssa.UnOp).X
		}
	}
}

// dropNilChecks leaves out the type assertions that go/ssa adds before the
// value of an interface method, x.M: makeclosure does this check, as gc has
// another text for it than for an assertion.
func (b *body) dropNilChecks() {
	for _, block := range b.fn.Blocks {
		for i, in := range block.Instrs {
			check, ok := in.(*ssa.TypeAssert)
			if !ok || check.CommaOk || len(*check.Referrers()) > 0 {
				continue
			}
			// For a type parameter, go/ssa asserts any(x).
			recv := check.X
			var toAny ssa.Instruction
			if conv, ok := recv.(ssa.Instruction); ok && !check.Pos().IsValid() {
				toAny = conv
				recv = *conv.Operands(nil)[0]
			}
			next := block.Instrs[i+1]
			if conv, ok := next.(*ssa.ChangeInterface); ok && conv.X == recv {
				recv = conv
				next = block.Instrs[i+2]
			}
			closure, ok := next.(*ssa.MakeClosure)
			if ok && closure.Bindings[0] == recv {
				b.dropped[check] = true
				if toAny != nil {
					b.dropped[toAny] = true
				}
			}
		}
	}
}

// findSizes replaces unsafe.Sizeof, unsafe.Alignof and unsafe.Offsetof, which
// are calls where their argument has a type parameter, by constants. Go does not evaluate the
// argument, so sizeof(*(*T)(nil)) is fine, but go/ssa does.
func (b *body) findSizes() {
	b.dropped = make(map[ssa.Instruction]bool)
	for _, block := range b.fn.Blocks {
		for _, in := range block.Instrs {
			name := builtinOf(in)
			if name != "Sizeof" && name != "Alignof" && name != "Offsetof" {
				continue
			}
			call := in.(*ssa.Call)
			arg := call.Call.Args[0]
			var size int64
			switch name {
			case "Sizeof":
				size = b.sizes.Sizeof(arg.Type())
			case "Alignof":
				size = b.sizes.Alignof(arg.Type())
			case "Offsetof":
				size = b.offset(arg)
			}
			b.values[call] = operand(operandConstant, b.constantOf(typeUintptr, constant.MakeInt64(size), call.Pos()))
			b.dropped[call] = true

			// Leave out what only computes the argument.
			var end token.Pos
			ast.Inspect(b.fn.Syntax(), func(n ast.Node) bool {
				if n, ok := n.(*ast.CallExpr); ok && n.Lparen == call.Pos() {
					end = n.Rparen
				}
				return !end.IsValid()
			})
			var drop func(ssa.Value)
			drop = func(v ssa.Value) {
				in, ok := v.(ssa.Instruction)
				if !ok || in.Pos() <= call.Pos() || in.Pos() >= end || b.dropped[in] {
					return
				}
				for _, user := range *v.Referrers() {
					if !b.dropped[user] {
						return
					}
				}
				b.dropped[in] = true
				for _, op := range in.Operands(nil) {
					if *op != nil {
						drop(*op)
					}
				}
			}
			drop(arg)
		}
	}
}

// offset returns the offset of a field in the struct x of the selector x.f. If
// the field is promoted, x.f also selects the embedded fields that lead to it,
// and those have the position of x.
func (b *body) offset(v ssa.Value) int64 {
	if load, ok := v.(*ssa.UnOp); ok {
		v = load.X
	}
	total := int64(0)
	for first := true; ; first = false {
		var x ssa.Value
		var field int
		switch v := v.(type) {
		case *ssa.FieldAddr:
			x, field = v.X, v.Field
		case *ssa.Field:
			x, field = v.X, v.Field
		}
		if x == nil || !first && b.isExplicit(v) {
			return total
		}
		t := x.Type().Underlying()
		if p, ok := t.(*types.Pointer); ok {
			t = p.Elem().Underlying()
		}
		fields := slices.Collect(t.(*types.Struct).Fields())
		total += b.sizes.Offsetsof(fields)[field]
		v = x
	}
}

// isExplicit reports whether the source names the field that an instruction selects.
func (b *body) isExplicit(v ssa.Value) bool {
	found := false
	ast.Inspect(b.fn.Syntax(), func(n ast.Node) bool {
		if n, ok := n.(*ast.SelectorExpr); ok && n.Sel.Pos() == v.Pos() {
			found = true
		}
		return !found
	})
	return found
}

func (b *body) operand(v ssa.Value, pos token.Pos) Operand {
	switch v := v.(type) {
	case nil:
		return 0
	case *ssa.Const:
		return operand(operandConstant, b.constant(v, pos))
	case *ssa.Global:
		return operand(operandGlobal, b.global(v))
	case *ssa.Function:
		return operand(operandFunction, b.function(v))
	}
	o, ok := b.values[v]
	if !ok {
		panic(b.position(pos).File + ": no value " + v.Name() + " in " + b.fn.String())
	}
	return o
}

// rangeCallPos returns the position of the loop if in is the call of the
// function that a range-over-func loop goes over, which go/ssa gives none.
func rangeCallPos(in ssa.Instruction) token.Pos {
	call, ok := in.(*ssa.Call)
	if !ok || len(call.Call.Args) != 1 {
		return token.NoPos
	}
	yield := call.Call.Args[0]
	if convert, ok := yield.(*ssa.ChangeType); ok {
		yield = convert.X
	}
	if closure, ok := yield.(*ssa.MakeClosure); ok {
		yield = closure.Fn
	}
	if fn, ok := yield.(*ssa.Function); ok && fn.Synthetic == rangeYield {
		return fn.Pos()
	}
	return token.NoPos
}

// returnPos returns where the block leaves the function, which go/ssa does not
// say of the deferred calls and of the end of the body.
func returnPos(block *ssa.BasicBlock) token.Pos {
	if last := block.Instrs[len(block.Instrs)-1]; last.Pos().IsValid() {
		return last.Pos()
	}
	switch syntax := block.Parent().Syntax().(type) {
	case *ast.FuncDecl:
		return syntax.Body.Rbrace
	case *ast.FuncLit:
		return syntax.Body.Rbrace
	}
	return token.NoPos
}

func (b *body) instruction(in ssa.Instruction) Instruction {
	pos := in.Pos()
	if _, ok := in.(*ssa.RunDefers); ok {
		pos = returnPos(in.Block())
	} else if !pos.IsValid() {
		pos = rangeCallPos(in)
	}
	i := Instruction{Pos: b.position(pos)}
	if v, ok := in.(ssa.Value); ok && b.values[v] != 0 {
		i.Type = b.typ(v.Type())
	}
	args := func(op Op, list ...ssa.Value) {
		i.Op = op
		for _, v := range list {
			i.Args = append(i.Args, b.operand(v, pos))
		}
	}
	// The form with a second result has the next code.
	commaOk := func(ok bool) {
		if ok {
			i.Op++
		}
	}

	switch in := in.(type) {
	case *ssa.Alloc:
		i.Op, i.Name = opLocal, in.Comment
		// Goroutines have small stacks, which cannot grow.
		if in.Heap || b.sizes.Sizeof(in.Type().Underlying().(*types.Pointer).Elem()) > maxLocalSize {
			i.Op = opNew
		}
	case *ssa.Phi:
		i.Op, i.Name = opPhi, in.Comment
		preds := in.Block().Preds
		order := make([]int, len(preds))
		for j := range order {
			order[j] = j
		}
		slices.SortFunc(order, func(x, y int) int { return cmp.Compare(preds[x].Index, preds[y].Index) })
		for _, j := range order {
			i.Blocks = append(i.Blocks, preds[j].Index)
			i.Args = append(i.Args, b.operand(in.Edges[j], pos))
		}
	case *ssa.BinOp:
		args(binaryOps[in.Op], in.X, in.Y)
	case *ssa.UnOp:
		args(unaryOps[in.Op], in.X)
		commaOk(in.CommaOk)
	case *ssa.Store:
		args(opStore, in.Addr, in.Val)
	case *ssa.ChangeType:
		args(opChangeType, in.X)
	case *ssa.Convert:
		args(opConvert, in.X)
	case *ssa.ChangeInterface:
		args(opChangeInterface, in.X)
	case *ssa.SliceToArrayPointer:
		args(opSliceToArray, in.X)
	case *ssa.MakeInterface:
		args(opMakeInterface, in.X)
		b.dynamic = append(b.dynamic, in.X.Type())
	case *ssa.TypeAssert:
		args(opTypeAssert, in.X)
		i.Assert = b.typ(in.AssertedType)
		if !types.IsInterface(in.AssertedType) {
			// The descriptor to compare with has to be the complete one.
			b.dynamic = append(b.dynamic, in.AssertedType)
		}
		commaOk(in.CommaOk)
	case *ssa.MakeClosure:
		args(opMakeClosure, append([]ssa.Value{in.Fn}, in.Bindings...)...)
	case *ssa.MakeSlice:
		args(opMakeSlice, in.Len, in.Cap)
	case *ssa.MakeMap:
		args(opMakeMap, in.Reserve)
	case *ssa.MakeChan:
		args(opMakeChan, in.Size)
	case *ssa.Slice:
		args(opSlice, in.X, in.Low, in.High, in.Max)
	case *ssa.FieldAddr:
		args(opFieldAddr, in.X)
		i.Index = in.Field
	case *ssa.Field:
		args(opField, in.X)
		i.Index = in.Field
	case *ssa.IndexAddr:
		args(opIndexAddr, in.X, in.Index)
	case *ssa.Index:
		args(opIndex, in.X, in.Index)
	case *ssa.Extract:
		args(opExtract, in.Tuple)
		i.Index = in.Index
	case *ssa.Lookup:
		args(opLookup, in.X, in.Index)
		commaOk(in.CommaOk)
	case *ssa.MapUpdate:
		args(opMapUpdate, in.Map, in.Key, in.Value)
	case *ssa.Range:
		args(opRange, in.X)
	case *ssa.Next:
		args(opNext, in.Iter)
	case *ssa.Send:
		args(opSend, in.Chan, in.X)
	case *ssa.Select:
		i.Op = opSelect
		if !in.Blocking {
			i.Op = opTrySelect
		}
		for _, state := range in.States {
			args(i.Op, state.Chan, state.Send)
		}
	case *ssa.Call:
		i.Op = opCall
		b.call(&i, &in.Call)
	case *ssa.Go:
		i.Op = opGo
		b.call(&i, &in.Call)
	case *ssa.Defer:
		i.Op = opDefer
		b.call(&i, &in.Call)
		i.Stack = b.operand(in.DeferStack, pos)
	case *ssa.RunDefers:
		i.Op = opRunDefers
	case *ssa.Jump:
		i.Op = opJump
		i.Blocks = []int{in.Block().Succs[0].Index}
	case *ssa.If:
		args(opIf, in.Cond)
		i.Blocks = []int{in.Block().Succs[0].Index, in.Block().Succs[1].Index}
	case *ssa.Return:
		args(opReturn, in.Results...)
	case *ssa.Panic:
		if state := b.rangePanics[in]; state != nil {
			args(opPanicRange, state)
		} else {
			args(opPanic, in.X)
		}
	default:
		b.errorf(pos, "GSIR has no instruction for %T: %v", in, in)
	}
	return i
}

func (b *body) call(i *Instruction, call *ssa.CallCommon) {
	builtin, isBuiltin := call.Value.(*ssa.Builtin)
	switch {
	case call.IsInvoke():
		i.Callee = calleeInvoke
		i.Value = b.operand(call.Value, call.Pos())
		t := b.file.underlying(b.typ(call.Value.Type()))
		i.Target = slices.IndexFunc(b.file.Types[t-firstType].Methods, func(m Method) bool {
			return m.Name == call.Method.Name() && m.Package == b.member(call.Method)
		})
	case isBuiltin:
		i.Callee = calleeBuiltin
		name := cmp.Or(builtinNames[builtin.Name()], builtin.Name())
		i.Target = slices.Index(builtins, name) + 1
		if i.Target == 0 {
			b.errorf(call.Pos(), "GSIR has no builtin %s", name)
		}
	default:
		i.Value = b.operand(call.Value, call.Pos())
	}
	for _, arg := range call.Args {
		i.Args = append(i.Args, b.operand(arg, call.Pos()))
	}
}

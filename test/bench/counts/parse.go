// Parses an expression, makes it simpler and computes it.
package main

type expression struct {
	operator    byte
	value       int
	left, right *expression
}

type parser struct {
	text string
	at   int
}

func (p *parser) peek() byte {
	if p.at == len(p.text) {
		return 0
	}
	return p.text[p.at]
}

func (p *parser) sum() *expression {
	left := p.product()
	for p.peek() == '+' || p.peek() == '-' {
		operator := p.peek()
		p.at++
		left = &expression{operator: operator, left: left, right: p.product()}
	}
	return left
}

func (p *parser) product() *expression {
	left := p.operand()
	for p.peek() == '*' {
		p.at++
		left = &expression{operator: '*', left: left, right: p.operand()}
	}
	return left
}

func (p *parser) operand() *expression {
	if p.peek() == '(' {
		p.at++
		e := p.sum()
		p.at++
		return e
	}
	start := p.at
	for p.peek() >= '0' && p.peek() <= '9' {
		p.at++
	}
	return &expression{value: number(p.text[start:p.at])}
}

func number(text string) int {
	n := 0
	for i := range len(text) {
		n = n*10 + int(text[i]-'0')
	}
	return n
}

func simplify(e *expression) *expression {
	if e.operator == 0 {
		return e
	}
	e.left = simplify(e.left)
	e.right = simplify(e.right)
	if e.operator == '*' && e.left.operator == 0 && e.left.value == 1 {
		return e.right
	}
	return e
}

func (e *expression) compute() int {
	switch e.operator {
	case '+':
		return e.left.compute() + e.right.compute()
	case '-':
		return e.left.compute() - e.right.compute()
	case '*':
		return e.left.compute() * e.right.compute()
	}
	return e.value
}

func main() {
	text := "1*(2+3*4)-5"
	for range 5 {
		text = "(" + text + ")*1+1*(" + text + ")"
	}
	sum := 0
	for range 10 {
		p := &parser{text: text}
		sum += simplify(p.sum()).compute()
	}
	println(sum)
}

// stderr

// Functions of strings, bytes and io, with readers and writers that goroutines share.
package main

import (
	"bytes"
	"io"
	"strings"
	"unicode"
)

// p prints values of the types that the functions return.
func p(name string, v ...any) {
	print(name)
	for _, x := range v {
		switch x := x.(type) {
		case string:
			print(" ", x)
		case int:
			print(" ", x)
		case bool:
			print(" ", x)
		case []string:
			print(" [", strings.Join(x, "|"), "]")
		case []byte:
			print(" ", string(x))
		case error:
			print(" error ", x.Error())
		case nil:
			print(" nil")
		case rune:
			print(" ", string(x))
		}
	}
	println()
}

// copied uses the copy of a builder, which panics.
func copied() {
	defer func() { p("copied", recover()) }()
	var b strings.Builder
	b.WriteString("x")
	c := b
	c.WriteString("y")
}

func main() {
	text := "The quick brown fox jumps over the lazy dog, the end."
	p("index", strings.Index(text, "fox"), strings.LastIndex(text, "the"), strings.IndexByte(text, 'z'), strings.IndexAny(text, "xyz"), strings.IndexRune(text, 'q'), strings.IndexFunc(text, unicode.IsPunct))
	p("long", strings.Index(strings.Repeat("ab", 1000)+"abc"+strings.Repeat("x", 100), "abcx"), strings.Count(strings.Repeat("aXb", 333), "Xb"))
	p("split", strings.Split(text, " "), strings.SplitN(text, " ", 3), strings.SplitAfter("a,b,c", ","), strings.Fields("  a  b c  "), strings.FieldsFunc("a1b2c", unicode.IsDigit))
	p("case", strings.ToUpper(text), strings.ToLower("ÄÖÜ ΑΒΓ"), strings.ToTitle("ǆ"), strings.EqualFold("Straße", "STRASSE"), strings.EqualFold("Σ", "ς"))
	p("trim", strings.TrimSpace(" \t x \n"), strings.Trim("xxhixx", "x"), strings.TrimLeft("xxhixx", "x"), strings.TrimPrefix(text, "The "), strings.TrimSuffix(text, "."), strings.TrimFunc("12ab34", unicode.IsDigit))
	p("replace", strings.Replace(text, "the", "a", 1), strings.ReplaceAll(text, "o", "0"), strings.ReplaceAll("abc", "", "-"))
	r := strings.NewReplacer("<", "&lt;", ">", "&gt;")
	p("replacer", r.Replace("a <b> c"), strings.NewReplacer("a", "1", "b", "2").Replace("abc"), strings.NewReplacer("hello", "HI", "hell", "H", "", "X").Replace("hello hell"), strings.NewReplacer("abc", "z").Replace("xxabcabc"))
	p("map", strings.Map(func(r rune) rune {
		if r == 'a' {
			return -1
		}
		return unicode.ToUpper(r)
	}, "banana ü"))
	before, after, found := strings.Cut("key=value", "=")
	p("cut", before, after, found, strings.Contains(text, "lazy"), strings.ContainsAny(text, "!."), strings.HasPrefix(text, "The"), strings.Compare("a", "b"))
	p("valid", strings.ToValidUTF8("a\xffb", "?"))
	for s := range strings.SplitSeq("x-y-z", "-") {
		p("seq", s)
	}
	for s := range strings.Lines("one\ntwo\nthree") {
		p("line", strings.TrimRight(s, "\n"))
	}
	var b strings.Builder
	for i := 0; i < 100; i++ {
		b.WriteByte(byte('a' + i%26))
		b.WriteRune('é')
	}
	p("builder", b.String(), b.Len())
	copied()
	sr := strings.NewReader("reader contents")
	buf := make([]byte, 6)
	n, err := sr.Read(buf)
	p("reader", n, err, buf[:n])
	all, err := io.ReadAll(sr)
	p("rest", all, err)
	var w bytes.Buffer
	w.WriteString("line 1\nline 2\n")
	l, err := w.ReadString('\n')
	p("buffer", l, err, w.Len())
	nn, err := io.Copy(&w, strings.NewReader(strings.Repeat("z", 5000)))
	p("copy", int(nn), err, w.Len(), bytes.Count(w.Bytes(), []byte("z")))
	p("bytes", bytes.Split([]byte("a b c"), []byte(" "))[1], bytes.Equal([]byte("a"), []byte("a")), bytes.TrimSpace([]byte("  x ")), bytes.Repeat([]byte("ab"), 3), bytes.ToUpper([]byte("éa")))
	pr, pw := io.Pipe()
	go func() {
		pw.Write([]byte("through the pipe"))
		pw.Close()
	}()
	all, err = io.ReadAll(io.TeeReader(io.LimitReader(pr, 11), &w))
	p("pipe", all, err, w.Len())
	pr.Close()
	all, err = io.ReadAll(io.NewSectionReader(strings.NewReader("0123456789"), 2, 5))
	p("section", all, err)
	all, err = io.ReadAll(io.MultiReader(strings.NewReader("one "), bytes.NewReader([]byte("two"))))
	p("multi", all, err)
	_, err = io.ReadFull(strings.NewReader("ab"), buf)
	p("full", err, err == io.ErrUnexpectedEOF)
}

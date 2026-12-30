// Package first has a name in front of the others, but it imports one of them.
package first

import "init_order/last"

var Value = last.Value + 1

func init() { println("first", Value) }

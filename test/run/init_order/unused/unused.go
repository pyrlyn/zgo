// Package unused has nothing to initialize, but it imports a package that has.
package unused

import _ "init_order/unused/dynamic"

var Value int

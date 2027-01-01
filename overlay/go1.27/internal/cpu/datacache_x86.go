// Copyright 2024 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

//go:build amd64

package cpu

// DataCacheSizes returns nil, because the sizes are not known.
func DataCacheSizes() []uintptr { return nil }

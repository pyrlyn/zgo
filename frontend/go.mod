module github.com/pyrlyn/zgo/frontend

go 1.27.1

require (
	github.com/pyrlyn/zgo/overlay v0.0.0
	golang.org/x/tools v0.54.0
)

replace github.com/pyrlyn/zgo/overlay => ../overlay

require (
	golang.org/x/mod v0.44.0 // indirect
	golang.org/x/sync v0.25.0 // indirect
)

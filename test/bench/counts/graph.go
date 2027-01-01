// Searches a graph, with a queue that appends and slices.
package main

type vertex struct {
	id, distance int
	edges        []*vertex
}

type graph struct{ all []*vertex }

func (g *graph) connect(a, b int) {
	g.all[a].edges = append(g.all[a].edges, g.all[b])
}

func (g *graph) search(from *vertex) int {
	for _, v := range g.all {
		v.distance = -1
	}
	from.distance = 0
	queue := []*vertex{from}
	last := 0
	for len(queue) > 0 {
		v := queue[0]
		queue = queue[1:]
		last = v.distance
		for _, to := range v.edges {
			if to.distance < 0 {
				to.distance = v.distance + 1
				queue = append(queue, to)
			}
		}
	}
	return last
}

func main() {
	g := &graph{}
	for i := range 500 {
		g.all = append(g.all, &vertex{id: i})
	}
	for i := range 500 {
		g.connect(i, (i*7+1)%500)
		g.connect(i, (i+1)%500)
		g.connect(i, (i*i)%500)
	}
	sum := 0
	for i := range 10 {
		sum += g.search(g.all[i*13])
	}
	println(sum)
	for _, v := range g.all {
		v.edges = nil
	}
}

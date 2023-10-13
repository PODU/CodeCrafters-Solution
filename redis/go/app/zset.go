package main

import (
	"math"
	"slices"
	"sort"
)

// sortedSet keeps members ordered by score, with ties broken by name.
// Two views of the same members: a map to look up a score, and a sorted
// slice to keep the order.
type sortedSet struct {
	scores  map[string]float64
	ordered []zmember
}

type zmember struct {
	score float64
	name  string
}

func newSortedSet() *sortedSet {
	return &sortedSet{scores: map[string]float64{}}
}

// compareScores orders like Java's Double.compare, where -0.0 comes before 0.0.
func compareScores(a, b float64) int {
	switch {
	case a < b:
		return -1
	case a > b:
		return 1
	}
	aNeg, bNeg := math.Signbit(a), math.Signbit(b)
	switch {
	case aNeg && !bNeg:
		return -1
	case !aNeg && bNeg:
		return 1
	}
	return 0
}

func (m zmember) compare(other zmember) int {
	if c := compareScores(m.score, other.score); c != 0 {
		return c
	}
	switch {
	case m.name < other.name:
		return -1
	case m.name > other.name:
		return 1
	}
	return 0
}

// position is where m is, or would go, in the ordered slice.
func (z *sortedSet) position(m zmember) int {
	return sort.Search(len(z.ordered), func(i int) bool { return z.ordered[i].compare(m) >= 0 })
}

// add reports true when the member is new, false when only its score changed.
func (z *sortedSet) add(name string, score float64) bool {
	previous, existed := z.scores[name]
	if existed {
		i := z.position(zmember{previous, name})
		z.ordered = slices.Delete(z.ordered, i, i+1)
	}
	z.scores[name] = score
	m := zmember{score, name}
	z.ordered = slices.Insert(z.ordered, z.position(m), m)
	return !existed
}

func (z *sortedSet) remove(name string) bool {
	score, ok := z.scores[name]
	if !ok {
		return false
	}
	delete(z.scores, name)
	i := z.position(zmember{score, name})
	z.ordered = slices.Delete(z.ordered, i, i+1)
	return true
}

func (z *sortedSet) score(name string) (float64, bool) {
	score, ok := z.scores[name]
	return score, ok
}

// rank is the zero-based position, if the member is here.
func (z *sortedSet) rank(name string) (int, bool) {
	score, ok := z.scores[name]
	if !ok {
		return 0, false
	}
	return z.position(zmember{score, name}), true
}

func (z *sortedSet) size() int {
	return len(z.scores)
}

// rangeNames returns the names from position start to stop, both included.
func (z *sortedSet) rangeNames(start, stop int) []string {
	names := make([]string, 0, stop-start+1)
	for _, m := range z.ordered[start : stop+1] {
		names = append(names, m.name)
	}
	return names
}

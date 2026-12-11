package main

import (
	"cmp"
	"slices"
)

// argmax returns the id with the highest score, the lower id on a tie.
func argmax(logits []float64) int {
	best := 0
	for i, v := range logits {
		if v > logits[best] {
			best = i
		}
	}
	return best
}

// sampleToken applies temperature, keeps the top-p nucleus, and walks the
// renormalised running total until it passes r.
func sampleToken(logits []float64, temperature, topP, r float64) int {
	scaled := make([]float64, len(logits))
	for i, v := range logits {
		scaled[i] = v / temperature
	}
	probs := softmax(scaled)

	order := make([]int, len(probs))
	for i := range order {
		order[i] = i
	}
	// Stable sort keeps the lower id first on a tie.
	slices.SortStableFunc(order, func(a, b int) int { return cmp.Compare(probs[b], probs[a]) })

	kept := make([]int, 0, len(order))
	var mass float64
	for _, id := range order {
		kept = append(kept, id)
		mass += probs[id]
		if mass >= topP {
			break
		}
	}
	var total float64
	for _, id := range kept {
		total += probs[id] / mass
		if total > r {
			return id
		}
	}
	return kept[len(kept)-1]
}

package main

import (
	"fmt"
	"math"
)

// config holds GPT-2's sizes, named as in its config.json.
type config struct {
	NEmbd      int `json:"n_embd"`
	NHead      int `json:"n_head"`
	NLayer     int `json:"n_layer"`
	NPositions int `json:"n_positions"`
	VocabSize  int `json:"vocab_size"`
}

const layerNormEps = 1e-5

// model is the loaded weights plus the sizes to read them with. Weights stay
// float32 as loaded; all arithmetic is done in float64.
type model struct {
	tensors map[string]tensor
	cfg     config
}

// layerCache keeps every past position's key and value for one layer. Each
// entry is n_embd wide; head h owns the slice [h*headDim, (h+1)*headDim).
type layerCache struct {
	keys   [][]float64
	values [][]float64
}

func (m *model) get(name string) tensor {
	t, ok := m.tensors[name]
	if !ok {
		fail(fmt.Errorf("missing tensor %s", name))
	}
	return t
}

func (t tensor) row(r int) []float32 {
	cols := t.Shape[len(t.Shape)-1]
	return t.Values[r*cols : (r+1)*cols]
}

// embedRow is row id of wte.weight plus row position of wpe.weight.
func (m *model) embedRow(id, position int) []float64 {
	tok := m.get("wte.weight").row(id)
	pos := m.get("wpe.weight").row(position)
	out := make([]float64, len(tok))
	for i := range tok {
		out[i] = float64(tok[i]) + float64(pos[i])
	}
	return out
}

func (m *model) embed(ids []int) [][]float64 {
	rows := make([][]float64, len(ids))
	for i, id := range ids {
		rows[i] = m.embedRow(id, i)
	}
	return rows
}

// linear computes rows × weight + bias, where weight has shape [in, out].
func linear(rows [][]float64, weight, bias tensor) [][]float64 {
	in, out := weight.Shape[0], weight.Shape[1]
	w, b := weight.Values, bias.Values
	result := make([][]float64, len(rows))
	for r, x := range rows {
		acc := make([]float64, out)
		for k := 0; k < in; k++ {
			xk := x[k]
			if xk == 0 {
				continue
			}
			wk := w[k*out : (k+1)*out]
			for j, v := range wk {
				acc[j] += xk * float64(v)
			}
		}
		for j := range acc {
			acc[j] += float64(b[j])
		}
		result[r] = acc
	}
	return result
}

func layerNorm(x []float64, weight, bias tensor) []float64 {
	n := float64(len(x))
	var mean float64
	for _, v := range x {
		mean += v
	}
	mean /= n
	var variance float64
	for _, v := range x {
		d := v - mean
		variance += d * d
	}
	variance /= n
	inv := 1 / math.Sqrt(variance+layerNormEps)
	out := make([]float64, len(x))
	for i, v := range x {
		out[i] = (v-mean)*inv*float64(weight.Values[i]) + float64(bias.Values[i])
	}
	return out
}

func (m *model) layerNormRows(rows [][]float64, prefix string) [][]float64 {
	w, b := m.get(prefix+".weight"), m.get(prefix+".bias")
	out := make([][]float64, len(rows))
	for i, r := range rows {
		out[i] = layerNorm(r, w, b)
	}
	return out
}

func gelu(x float64) float64 {
	return 0.5 * x * (1 + math.Tanh(math.Sqrt(2/math.Pi)*(x+0.044715*x*x*x)))
}

// softmax subtracts the largest value first, so huge negative logits survive.
func softmax(values []float64) []float64 {
	peak := values[0]
	for _, v := range values[1:] {
		if v > peak {
			peak = v
		}
	}
	out := make([]float64, len(values))
	var sum float64
	for i, v := range values {
		out[i] = math.Exp(v - peak)
		sum += out[i]
	}
	for i := range out {
		out[i] /= sum
	}
	return out
}

// attention runs causal multi-head self-attention for one layer. Each row's
// key and value are appended to cache first, then the row attends to every
// cached position up to and including itself. With a fresh cache this is
// plain causal attention over rows.
func (m *model) attention(layer int, rows [][]float64, cache *layerCache) [][]float64 {
	prefix := fmt.Sprintf("h.%d.attn.", layer)
	qkv := linear(rows, m.get(prefix+"c_attn.weight"), m.get(prefix+"c_attn.bias"))
	nEmbd := len(rows[0])
	nHead := m.cfg.NHead
	headDim := nEmbd / nHead
	scale := math.Sqrt(float64(headDim))

	start := len(cache.keys)
	for _, row := range qkv {
		cache.keys = append(cache.keys, row[nEmbd:2*nEmbd])
		cache.values = append(cache.values, row[2*nEmbd:3*nEmbd])
	}

	concat := make([][]float64, len(rows))
	for i, row := range qkv {
		out := make([]float64, nEmbd)
		visible := start + i + 1
		for h := 0; h < nHead; h++ {
			base := h * headDim
			q := row[base : base+headDim]
			scores := make([]float64, visible)
			for j := 0; j < visible; j++ {
				k := cache.keys[j][base : base+headDim]
				var dot float64
				for d := range q {
					dot += q[d] * k[d]
				}
				scores[j] = dot / scale
			}
			weights := softmax(scores)
			for j, p := range weights {
				v := cache.values[j][base : base+headDim]
				for d := range v {
					out[base+d] += p * v[d]
				}
			}
		}
		concat[i] = out
	}
	return linear(concat, m.get(prefix+"c_proj.weight"), m.get(prefix+"c_proj.bias"))
}

func addRows(a, b [][]float64) [][]float64 {
	out := make([][]float64, len(a))
	for i := range a {
		out[i] = make([]float64, len(a[i]))
		for j := range a[i] {
			out[i][j] = a[i][j] + b[i][j]
		}
	}
	return out
}

// block runs one transformer block: x + attn(ln_1(x)), then h + mlp(ln_2(h)).
func (m *model) block(layer int, rows [][]float64, cache *layerCache) [][]float64 {
	prefix := fmt.Sprintf("h.%d.", layer)
	hidden := addRows(rows, m.attention(layer, m.layerNormRows(rows, prefix+"ln_1"), cache))
	normed := m.layerNormRows(hidden, prefix+"ln_2")
	wide := linear(normed, m.get(prefix+"mlp.c_fc.weight"), m.get(prefix+"mlp.c_fc.bias"))
	for _, r := range wide {
		for j, v := range r {
			r[j] = gelu(v)
		}
	}
	return addRows(hidden, linear(wide, m.get(prefix+"mlp.c_proj.weight"), m.get(prefix+"mlp.c_proj.bias")))
}

func (m *model) newCache() []layerCache {
	return make([]layerCache, m.cfg.NLayer)
}

// forward runs rows through every block, filling caches as it goes.
func (m *model) forward(rows [][]float64, caches []layerCache) [][]float64 {
	for layer := 0; layer < m.cfg.NLayer; layer++ {
		rows = m.block(layer, rows, &caches[layer])
	}
	return rows
}

// score turns the last row into one logit per token, using the tied wte.
func (m *model) score(last []float64) []float64 {
	normed := layerNorm(last, m.get("ln_f.weight"), m.get("ln_f.bias"))
	wte := m.get("wte.weight")
	vocab := wte.Shape[0]
	logits := make([]float64, vocab)
	for t := 0; t < vocab; t++ {
		r := wte.row(t)
		var dot float64
		for i, v := range r {
			dot += normed[i] * float64(v)
		}
		logits[t] = dot
	}
	return logits
}

func (m *model) logits(ids []int) []float64 {
	hidden := m.forward(m.embed(ids), m.newCache())
	return m.score(hidden[len(hidden)-1])
}

type sampler func(step int, logits []float64) int

// generate decodes count new tokens with a KV cache: the prompt runs through
// the blocks once, then each new token runs as a single row.
func (m *model) generate(ids []int, count int, pick sampler) []int {
	caches := m.newCache()
	hidden := m.forward(m.embed(ids), caches)
	out := make([]int, 0, count)
	for step := 0; step < count; step++ {
		next := pick(step, m.score(hidden[len(hidden)-1]))
		out = append(out, next)
		if step == count-1 {
			break
		}
		position := len(ids) + step
		hidden = m.forward([][]float64{m.embedRow(next, position)}, caches)
	}
	return out
}

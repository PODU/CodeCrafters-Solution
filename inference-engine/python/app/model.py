"""GPT-2 forward pass in pure Python.

Weights stay as the loader's float32 memoryviews; activations are Python
floats (float64). Dot products go through math.sumprod, which runs in C, and
a column of a [in, out] weight is the strided view values[j::out], so nothing
is ever copied or transposed.
"""

import math

LN_EPS = 1e-5
GELU_C = math.sqrt(2 / math.pi)
sumprod = math.sumprod


class Model:
    def __init__(self, tensors, config=None):
        self.tensors = tensors
        self.config = config or {}
        self._columns = {}

    def values(self, name):
        try:
            return self.tensors[name]["values"]
        except KeyError:
            raise SystemExit(f"missing tensor {name}")

    def shape(self, name):
        return self.tensors[name]["shape"]

    def row(self, name, r):
        cols = self.shape(name)[-1]
        return self.values(name)[r * cols : (r + 1) * cols]

    def columns(self, name):
        """Strided views of each column of a [in, out] weight, cached."""
        cols = self._columns.get(name)
        if cols is None:
            values = self.values(name)
            out = self.shape(name)[1]
            cols = [values[j::out] for j in range(out)]
            self._columns[name] = cols
        return cols

    def embed_row(self, token, position):
        tok = self.row("wte.weight", token)
        pos = self.row("wpe.weight", position)
        return [a + b for a, b in zip(tok, pos)]

    def embed(self, ids):
        return [self.embed_row(token, i) for i, token in enumerate(ids)]

    def linear(self, rows, prefix):
        cols = self.columns(prefix + ".weight")
        bias = self.values(prefix + ".bias").tolist()
        return [[sumprod(row, col) + b for col, b in zip(cols, bias)] for row in rows]

    def layer_norm(self, row, prefix):
        weight = self.values(prefix + ".weight")
        bias = self.values(prefix + ".bias")
        n = len(row)
        mean = sum(row) / n
        variance = sum((x - mean) * (x - mean) for x in row) / n
        inv = 1 / math.sqrt(variance + LN_EPS)
        return [(x - mean) * inv * w + b for x, w, b in zip(row, weight, bias)]

    def attention(self, layer, rows, cache):
        """Causal multi-head attention. cache is {"keys": [], "values": []}
        for this layer; every row's key and value are appended to it, and each
        row attends to all cached positions up to and including itself."""
        prefix = f"h.{layer}.attn"
        n_embd = len(rows[0])
        n_head = self.config["n_head"]
        head_dim = n_embd // n_head
        scale = math.sqrt(head_dim)

        qkv = self.linear(rows, prefix + ".c_attn")
        keys, values = cache["keys"], cache["values"]
        start = len(keys)
        for row in qkv:
            keys.append(row[n_embd : 2 * n_embd])
            values.append(row[2 * n_embd :])

        concat = []
        for i, row in enumerate(qkv):
            visible = start + i + 1
            out = []
            for h in range(n_head):
                lo, hi = h * head_dim, (h + 1) * head_dim
                q = row[lo:hi]
                scores = [sumprod(q, keys[j][lo:hi]) / scale for j in range(visible)]
                weights = softmax(scores)
                head_vals = [values[j][lo:hi] for j in range(visible)]
                for d in range(head_dim):
                    out.append(sumprod(weights, [v[d] for v in head_vals]))
            concat.append(out)
        return self.linear(concat, prefix + ".c_proj")

    def block(self, layer, rows, cache):
        prefix = f"h.{layer}"
        normed = [self.layer_norm(r, prefix + ".ln_1") for r in rows]
        attended = self.attention(layer, normed, cache)
        hidden = [[a + b for a, b in zip(r, o)] for r, o in zip(rows, attended)]
        normed = [self.layer_norm(r, prefix + ".ln_2") for r in hidden]
        wide = [[gelu(x) for x in r] for r in self.linear(normed, prefix + ".mlp.c_fc")]
        out = self.linear(wide, prefix + ".mlp.c_proj")
        return [[a + b for a, b in zip(r, o)] for r, o in zip(hidden, out)]

    def new_cache(self):
        return [{"keys": [], "values": []} for _ in range(self.config["n_layer"])]

    def forward(self, rows, caches):
        for layer in range(self.config["n_layer"]):
            rows = self.block(layer, rows, caches[layer])
        return rows

    def score(self, last):
        normed = self.layer_norm(last, "ln_f")
        wte = self.values("wte.weight")
        vocab, n_embd = self.shape("wte.weight")
        return [sumprod(normed, wte[t * n_embd : (t + 1) * n_embd]) for t in range(vocab)]

    def logits(self, ids):
        hidden = self.forward(self.embed(ids), self.new_cache())
        return self.score(hidden[-1])

    def generate(self, ids, count, pick):
        """KV-cached decoding: the prompt runs once, then one row per token."""
        caches = self.new_cache()
        hidden = self.forward(self.embed(ids), caches)
        out = []
        for step in range(count):
            token = pick(step, self.score(hidden[-1]))
            out.append(token)
            if step == count - 1:
                break
            position = len(ids) + step
            hidden = self.forward([self.embed_row(token, position)], caches)
        return out


def gelu(x):
    return 0.5 * x * (1 + math.tanh(GELU_C * (x + 0.044715 * x * x * x)))


def softmax(values):
    peak = max(values)
    exps = [math.exp(v - peak) for v in values]
    total = sum(exps)
    return [e / total for e in exps]

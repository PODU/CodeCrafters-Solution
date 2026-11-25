import type { Tensor } from "./safetensors.ts";

/** GPT-2's sizes, named as in its config.json. */
export interface Config {
  n_embd: number;
  n_head: number;
  n_layer: number;
  n_positions: number;
  vocab_size: number;
}

/** Every past position's key and value for one layer (n_embd wide each). */
export interface LayerCache {
  keys: Float64Array[];
  values: Float64Array[];
}

type Row = Float64Array;

const LN_EPS = 1e-5;
const GELU_C = Math.sqrt(2 / Math.PI);

export function gelu(x: number): number {
  return 0.5 * x * (1 + Math.tanh(GELU_C * (x + 0.044715 * x * x * x)));
}

/** Subtracts the largest value first, so huge negative logits survive. */
export function softmax(values: ArrayLike<number>): Float64Array {
  let peak = values[0]!;
  for (let i = 1; i < values.length; i++) if (values[i]! > peak) peak = values[i]!;
  const out = new Float64Array(values.length);
  let sum = 0;
  for (let i = 0; i < values.length; i++) {
    out[i] = Math.exp(values[i]! - peak);
    sum += out[i]!;
  }
  for (let i = 0; i < out.length; i++) out[i]! /= sum;
  return out;
}

/** Weights stay float32 as loaded; all arithmetic is done in float64. */
export class Model {
  private readonly tensors: Map<string, Tensor>;
  readonly config: Config;

  constructor(tensors: Map<string, Tensor>, config: Config = {} as Config) {
    this.tensors = tensors;
    this.config = config;
  }

  private get(name: string): Tensor {
    const t = this.tensors.get(name);
    if (!t) throw new Error(`missing tensor ${name}`);
    return t;
  }

  private row(name: string, r: number) {
    const t = this.get(name);
    const cols = t.shape[t.shape.length - 1]!;
    return t.values.subarray(r * cols, (r + 1) * cols);
  }

  embedRow(token: number, position: number): Row {
    const tok = this.row("wte.weight", token);
    const pos = this.row("wpe.weight", position);
    const out = new Float64Array(tok.length);
    for (let i = 0; i < tok.length; i++) out[i] = tok[i]! + pos[i]!;
    return out;
  }

  embed(ids: number[]): Row[] {
    return ids.map((id, i) => this.embedRow(id, i));
  }

  /** rows × weight + bias, where weight has shape [in, out]. */
  private linear(rows: Row[], prefix: string): Row[] {
    const weight = this.get(`${prefix}.weight`);
    const bias = this.get(`${prefix}.bias`).values;
    const [inDim, outDim] = weight.shape as [number, number];
    const w = weight.values;
    return rows.map((x) => {
      const acc = new Float64Array(outDim);
      for (let k = 0; k < inDim; k++) {
        const xk = x[k]!;
        if (xk === 0) continue;
        const base = k * outDim;
        for (let j = 0; j < outDim; j++) acc[j]! += xk * w[base + j]!;
      }
      for (let j = 0; j < outDim; j++) acc[j]! += bias[j]!;
      return acc;
    });
  }

  private layerNorm(x: Row, prefix: string): Row {
    const weight = this.get(`${prefix}.weight`).values;
    const bias = this.get(`${prefix}.bias`).values;
    const n = x.length;
    let mean = 0;
    for (let i = 0; i < n; i++) mean += x[i]!;
    mean /= n;
    let variance = 0;
    for (let i = 0; i < n; i++) variance += (x[i]! - mean) * (x[i]! - mean);
    variance /= n;
    const inv = 1 / Math.sqrt(variance + LN_EPS);
    const out = new Float64Array(n);
    for (let i = 0; i < n; i++) out[i] = (x[i]! - mean) * inv * weight[i]! + bias[i]!;
    return out;
  }

  /**
   * Causal multi-head attention. Each row's key and value are appended to the
   * cache first, then the row attends to every cached position up to and
   * including itself. With an empty cache this is plain causal attention.
   */
  attention(layer: number, rows: Row[], cache: LayerCache): Row[] {
    const prefix = `h.${layer}.attn`;
    const nEmbd = rows[0]!.length;
    const nHead = this.config.n_head;
    const headDim = nEmbd / nHead;
    const scale = Math.sqrt(headDim);

    const qkv = this.linear(rows, `${prefix}.c_attn`);
    const start = cache.keys.length;
    for (const row of qkv) {
      cache.keys.push(row.subarray(nEmbd, 2 * nEmbd));
      cache.values.push(row.subarray(2 * nEmbd, 3 * nEmbd));
    }

    const concat = qkv.map((row, i) => {
      const out = new Float64Array(nEmbd);
      const visible = start + i + 1;
      for (let h = 0; h < nHead; h++) {
        const base = h * headDim;
        const scores = new Float64Array(visible);
        for (let j = 0; j < visible; j++) {
          const k = cache.keys[j]!;
          let dot = 0;
          for (let d = 0; d < headDim; d++) dot += row[base + d]! * k[base + d]!;
          scores[j] = dot / scale;
        }
        const weights = softmax(scores);
        for (let j = 0; j < visible; j++) {
          const v = cache.values[j]!;
          const p = weights[j]!;
          for (let d = 0; d < headDim; d++) out[base + d]! += p * v[base + d]!;
        }
      }
      return out;
    });
    return this.linear(concat, `${prefix}.c_proj`);
  }

  /** x + attn(ln_1(x)), then h + mlp(ln_2(h)). */
  block(layer: number, rows: Row[], cache: LayerCache): Row[] {
    const prefix = `h.${layer}`;
    const attended = this.attention(
      layer,
      rows.map((r) => this.layerNorm(r, `${prefix}.ln_1`)),
      cache,
    );
    const hidden = rows.map((r, i) => addRow(r, attended[i]!));
    const wide = this.linear(
      hidden.map((r) => this.layerNorm(r, `${prefix}.ln_2`)),
      `${prefix}.mlp.c_fc`,
    );
    for (const r of wide) for (let j = 0; j < r.length; j++) r[j] = gelu(r[j]!);
    const out = this.linear(wide, `${prefix}.mlp.c_proj`);
    return hidden.map((r, i) => addRow(r, out[i]!));
  }

  newCache(): LayerCache[] {
    return Array.from({ length: this.config.n_layer }, () => ({ keys: [], values: [] }));
  }

  forward(rows: Row[], caches: LayerCache[]): Row[] {
    for (let layer = 0; layer < this.config.n_layer; layer++) {
      rows = this.block(layer, rows, caches[layer]!);
    }
    return rows;
  }

  /** One logit per token for the last row, using the tied wte table. */
  score(last: Row): Float64Array {
    const normed = this.layerNorm(last, "ln_f");
    const wte = this.get("wte.weight");
    const [vocab, nEmbd] = wte.shape as [number, number];
    const w = wte.values;
    const logits = new Float64Array(vocab);
    for (let t = 0; t < vocab; t++) {
      const base = t * nEmbd;
      let dot = 0;
      for (let i = 0; i < nEmbd; i++) dot += normed[i]! * w[base + i]!;
      logits[t] = dot;
    }
    return logits;
  }

  logits(ids: number[]): Float64Array {
    const hidden = this.forward(this.embed(ids), this.newCache());
    return this.score(hidden[hidden.length - 1]!);
  }

  /** KV-cached decoding: the prompt runs once, then one row per new token. */
  generate(ids: number[], count: number, pick: (step: number, logits: Float64Array) => number) {
    const caches = this.newCache();
    let hidden = this.forward(this.embed(ids), caches);
    const out: number[] = [];
    for (let step = 0; step < count; step++) {
      const token = pick(step, this.score(hidden[hidden.length - 1]!));
      out.push(token);
      if (step === count - 1) break;
      hidden = this.forward([this.embedRow(token, ids.length + step)], caches);
    }
    return out;
  }
}

function addRow(a: Row, b: Row): Row {
  const out = new Float64Array(a.length);
  for (let i = 0; i < a.length; i++) out[i] = a[i]! + b[i]!;
  return out;
}

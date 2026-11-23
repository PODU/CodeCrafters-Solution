//! GPT-2's forward pass. Weights stay `f32` as loaded; all arithmetic is `f64`.

use std::collections::HashMap;

use crate::safetensors::Tensor;

const LN_EPS: f64 = 1e-5;

/// GPT-2's sizes, named as in its config.json.
#[derive(Default, Clone)]
#[allow(dead_code)]
pub struct Config {
    pub n_embd: usize,
    pub n_head: usize,
    pub n_layer: usize,
    pub n_positions: usize,
    pub vocab_size: usize,
}

impl Config {
    pub fn from_json(value: &serde_json::Value) -> Self {
        let field = |name: &str| value[name].as_u64().unwrap_or(0) as usize;
        Config {
            n_embd: field("n_embd"),
            n_head: field("n_head"),
            n_layer: field("n_layer"),
            n_positions: field("n_positions"),
            vocab_size: field("vocab_size"),
        }
    }
}

/// Every past position's key and value for one layer, each `n_embd` wide.
/// Head `h` owns the slice `h*head_dim..(h+1)*head_dim`.
#[derive(Default)]
pub struct LayerCache {
    keys: Vec<Vec<f64>>,
    values: Vec<Vec<f64>>,
}

pub type Row = Vec<f64>;

pub struct Model {
    tensors: HashMap<String, Tensor>,
    pub config: Config,
}

pub fn gelu(x: f64) -> f64 {
    let c = (2.0 / std::f64::consts::PI).sqrt();
    0.5 * x * (1.0 + (c * (x + 0.044715 * x * x * x)).tanh())
}

/// Subtracts the largest value first, so huge negative logits survive.
pub fn softmax(values: &[f64]) -> Vec<f64> {
    let peak = values.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let mut out: Vec<f64> = values.iter().map(|v| (v - peak).exp()).collect();
    let sum: f64 = out.iter().sum();
    for v in &mut out {
        *v /= sum;
    }
    out
}

fn add_rows(a: &[Row], b: &[Row]) -> Vec<Row> {
    a.iter()
        .zip(b)
        .map(|(x, y)| x.iter().zip(y).map(|(p, q)| p + q).collect())
        .collect()
}

impl Model {
    pub fn new(tensors: HashMap<String, Tensor>, config: Config) -> Self {
        Model { tensors, config }
    }

    fn get(&self, name: &str) -> &Tensor {
        self.tensors.get(name).unwrap_or_else(|| {
            eprintln!("missing tensor {name}");
            std::process::exit(1);
        })
    }

    pub fn embed_row(&self, token: usize, position: usize) -> Row {
        let tok = self.get("wte.weight").row(token);
        let pos = self.get("wpe.weight").row(position);
        tok.iter().zip(pos).map(|(a, b)| *a as f64 + *b as f64).collect()
    }

    pub fn embed(&self, ids: &[usize]) -> Vec<Row> {
        ids.iter().enumerate().map(|(i, &id)| self.embed_row(id, i)).collect()
    }

    /// rows × weight + bias, where weight has shape [in, out].
    fn linear(&self, rows: &[Row], prefix: &str) -> Vec<Row> {
        let weight = self.get(&format!("{prefix}.weight"));
        let bias = &self.get(&format!("{prefix}.bias")).values;
        let (in_dim, out_dim) = (weight.shape[0], weight.shape[1]);
        rows.iter()
            .map(|x| {
                let mut acc = vec![0.0f64; out_dim];
                for (k, &xk) in x.iter().enumerate().take(in_dim) {
                    if xk == 0.0 {
                        continue;
                    }
                    let wk = &weight.values[k * out_dim..(k + 1) * out_dim];
                    for (a, &w) in acc.iter_mut().zip(wk) {
                        *a += xk * w as f64;
                    }
                }
                for (a, &b) in acc.iter_mut().zip(bias) {
                    *a += b as f64;
                }
                acc
            })
            .collect()
    }

    fn layer_norm(&self, x: &[f64], prefix: &str) -> Row {
        let weight = &self.get(&format!("{prefix}.weight")).values;
        let bias = &self.get(&format!("{prefix}.bias")).values;
        let n = x.len() as f64;
        let mean = x.iter().sum::<f64>() / n;
        let variance = x.iter().map(|v| (v - mean) * (v - mean)).sum::<f64>() / n;
        let inv = 1.0 / (variance + LN_EPS).sqrt();
        x.iter()
            .enumerate()
            .map(|(i, v)| (v - mean) * inv * weight[i] as f64 + bias[i] as f64)
            .collect()
    }

    fn layer_norm_rows(&self, rows: &[Row], prefix: &str) -> Vec<Row> {
        rows.iter().map(|r| self.layer_norm(r, prefix)).collect()
    }

    /// Causal multi-head attention. Each row's key and value are appended to
    /// the cache first, then the row attends to every cached position up to
    /// and including itself. With an empty cache this is plain causal attention.
    pub fn attention(&self, layer: usize, rows: &[Row], cache: &mut LayerCache) -> Vec<Row> {
        let prefix = format!("h.{layer}.attn");
        let n_embd = rows[0].len();
        let n_head = self.config.n_head;
        let head_dim = n_embd / n_head;
        let scale = (head_dim as f64).sqrt();

        let qkv = self.linear(rows, &format!("{prefix}.c_attn"));
        let start = cache.keys.len();
        for row in &qkv {
            cache.keys.push(row[n_embd..2 * n_embd].to_vec());
            cache.values.push(row[2 * n_embd..3 * n_embd].to_vec());
        }

        let concat: Vec<Row> = qkv
            .iter()
            .enumerate()
            .map(|(i, row)| {
                let visible = start + i + 1;
                let mut out = vec![0.0f64; n_embd];
                for h in 0..n_head {
                    let span = h * head_dim..(h + 1) * head_dim;
                    let q = &row[span.clone()];
                    let scores: Vec<f64> = cache.keys[..visible]
                        .iter()
                        .map(|k| {
                            q.iter().zip(&k[span.clone()]).map(|(a, b)| a * b).sum::<f64>() / scale
                        })
                        .collect();
                    let weights = softmax(&scores);
                    for (p, v) in weights.iter().zip(&cache.values[..visible]) {
                        for (o, x) in out[span.clone()].iter_mut().zip(&v[span.clone()]) {
                            *o += p * x;
                        }
                    }
                }
                out
            })
            .collect();
        self.linear(&concat, &format!("{prefix}.c_proj"))
    }

    /// x + attn(ln_1(x)), then h + mlp(ln_2(h)).
    pub fn block(&self, layer: usize, rows: &[Row], cache: &mut LayerCache) -> Vec<Row> {
        let prefix = format!("h.{layer}");
        let normed = self.layer_norm_rows(rows, &format!("{prefix}.ln_1"));
        let hidden = add_rows(rows, &self.attention(layer, &normed, cache));
        let normed = self.layer_norm_rows(&hidden, &format!("{prefix}.ln_2"));
        let mut wide = self.linear(&normed, &format!("{prefix}.mlp.c_fc"));
        for r in &mut wide {
            for v in r.iter_mut() {
                *v = gelu(*v);
            }
        }
        add_rows(&hidden, &self.linear(&wide, &format!("{prefix}.mlp.c_proj")))
    }

    fn new_cache(&self) -> Vec<LayerCache> {
        (0..self.config.n_layer).map(|_| LayerCache::default()).collect()
    }

    fn forward(&self, mut rows: Vec<Row>, caches: &mut [LayerCache]) -> Vec<Row> {
        for (layer, cache) in caches.iter_mut().enumerate() {
            rows = self.block(layer, &rows, cache);
        }
        rows
    }

    /// One logit per token for the last row, using the tied wte table.
    fn score(&self, last: &[f64]) -> Vec<f64> {
        let normed = self.layer_norm(last, "ln_f");
        let wte = self.get("wte.weight");
        let n_embd = wte.shape[1];
        wte.values
            .chunks_exact(n_embd)
            .map(|r| r.iter().zip(&normed).map(|(w, x)| *w as f64 * x).sum())
            .collect()
    }

    pub fn logits(&self, ids: &[usize]) -> Vec<f64> {
        let mut caches = self.new_cache();
        let hidden = self.forward(self.embed(ids), &mut caches);
        self.score(hidden.last().expect("at least one id"))
    }

    /// KV-cached decoding: the prompt runs once, then one row per new token.
    pub fn generate(
        &self,
        ids: &[usize],
        count: usize,
        mut pick: impl FnMut(usize, &[f64]) -> usize,
    ) -> Vec<usize> {
        let mut caches = self.new_cache();
        let mut hidden = self.forward(self.embed(ids), &mut caches);
        let mut out = Vec::with_capacity(count);
        for step in 0..count {
            let token = pick(step, &self.score(hidden.last().expect("at least one id")));
            out.push(token);
            if step + 1 == count {
                break;
            }
            hidden = self.forward(vec![self.embed_row(token, ids.len() + step)], &mut caches);
        }
        out
    }
}

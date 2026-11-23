use std::collections::HashMap;
use std::fs;

use anyhow::{Context, Result, bail};

pub struct Tensor {
    pub dtype: String,
    pub shape: Vec<usize>,
    pub values: Vec<f32>,
}

impl Tensor {
    /// Row `r` of a tensor, cut by its last dimension.
    pub fn row(&self, r: usize) -> &[f32] {
        let cols = *self.shape.last().unwrap_or(&1);
        &self.values[r * cols..(r + 1) * cols]
    }
}

pub fn load_tensors(path: &str) -> Result<HashMap<String, Tensor>> {
    let file = fs::read(path).with_context(|| format!("reading {path}"))?;
    let header_len = u64::from_le_bytes(file[0..8].try_into()?) as usize;
    let header: serde_json::Map<String, serde_json::Value> =
        serde_json::from_slice(&file[8..8 + header_len]).context("parsing header")?;
    let data = &file[8 + header_len..];

    let mut tensors = HashMap::new();
    for (name, info) in &header {
        if name == "__metadata__" {
            continue;
        }
        let dtype = info["dtype"].as_str().context("dtype")?.to_string();
        let shape: Vec<usize> = info["shape"]
            .as_array()
            .context("shape")?
            .iter()
            .map(|dim| dim.as_u64().unwrap_or(0) as usize)
            .collect();
        let offsets = info["data_offsets"].as_array().context("data_offsets")?;
        let start = offsets[0].as_u64().context("offset")? as usize;
        let end = offsets[1].as_u64().context("offset")? as usize;
        let chunks = data[start..end].as_chunks::<4>().0;
        let values: Vec<f32> = match dtype.as_str() {
            "F32" => chunks.iter().map(|c| f32::from_le_bytes(*c)).collect(),
            "I32" => chunks.iter().map(|c| i32::from_le_bytes(*c) as f32).collect(),
            other => bail!("unsupported dtype {other}"),
        };
        tensors.insert(name.clone(), Tensor { dtype, shape, values });
    }
    Ok(tensors)
}

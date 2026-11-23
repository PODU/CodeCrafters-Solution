mod model;
mod safetensors;
mod sampling;

use std::env;
use std::fs;
use std::io::{self, Read};
use std::process;

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};

use model::{Config, LayerCache, Model, Row};
use safetensors::load_tensors;
use sampling::{argmax, sample_token};

fn read_json(path: &str) -> Result<Value> {
    let raw = fs::read_to_string(path).with_context(|| format!("reading {path}"))?;
    serde_json::from_str(&raw).with_context(|| format!("parsing {path}"))
}

fn read_ids(path: &str) -> Result<Vec<usize>> {
    read_json(path)?
        .as_array()
        .context("ids must be a JSON array")?
        .iter()
        .map(|v| v.as_u64().map(|n| n as usize).ok_or_else(|| anyhow!("bad id {v}")))
        .collect()
}

fn read_rows(path: &str) -> Result<Vec<Row>> {
    read_json(path)?
        .as_array()
        .context("input must be a JSON array of rows")?
        .iter()
        .map(|row| {
            row.as_array()
                .context("each row must be an array")?
                .iter()
                .map(|v| v.as_f64().ok_or_else(|| anyhow!("bad number {v}")))
                .collect()
        })
        .collect()
}

fn load_model(weights: &str, config: Option<&str>) -> Result<Model> {
    let config = match config {
        Some(path) => Config::from_json(&read_json(path)?),
        None => Config::default(),
    };
    Ok(Model::new(load_tensors(weights)?, config))
}

fn inspect(path: &str) -> Result<Value> {
    let tensors = load_tensors(path)?;
    let mut names: Vec<&String> = tensors.keys().collect();
    names.sort();
    Ok(names
        .iter()
        .map(|name| {
            let t = &tensors[*name];
            let first: Vec<f64> = t.values.iter().take(4).map(|&v| v as f64).collect();
            json!({ "name": name, "dtype": t.dtype, "shape": t.shape, "first": first })
        })
        .collect())
}

fn read_random(count: usize) -> Result<Vec<f64>> {
    let mut text = String::new();
    io::stdin().read_to_string(&mut text)?;
    let numbers = text
        .split_whitespace()
        .map(|s| s.parse::<f64>().with_context(|| format!("bad random number {s:?}")))
        .collect::<Result<Vec<f64>>>()?;
    if numbers.len() < count {
        bail!("expected {count} random numbers on stdin, got {}", numbers.len());
    }
    Ok(numbers)
}

fn run(args: &[String]) -> Result<Value> {
    let arg = |i: usize| -> Result<&str> {
        args.get(i).map(String::as_str).ok_or_else(|| anyhow!("{} needs more arguments", args[0]))
    };
    match args[0].as_str() {
        "inspect" => inspect(arg(1)?),
        "embed" => {
            let model = load_model(arg(1)?, None)?;
            Ok(json!(model.embed(&read_ids(arg(2)?)?)))
        }
        command @ ("attn" | "block") => {
            let model = load_model(arg(1)?, Some(arg(2)?))?;
            let layer: usize = arg(3)?.parse().context("layer must be a number")?;
            let rows = read_rows(arg(4)?)?;
            let mut cache = LayerCache::default();
            Ok(json!(if command == "attn" {
                model.attention(layer, &rows, &mut cache)
            } else {
                model.block(layer, &rows, &mut cache)
            }))
        }
        "logits" => {
            let model = load_model(arg(1)?, Some(arg(2)?))?;
            Ok(json!(model.logits(&read_ids(arg(3)?)?)))
        }
        "generate" => {
            let model = load_model(arg(1)?, Some(arg(2)?))?;
            let ids = read_ids(arg(3)?)?;
            let spec = read_json(arg(4)?)?;
            let count = spec["count"].as_u64().context("tokens.json needs a count")? as usize;
            let out = match spec.get("temperature").and_then(Value::as_f64) {
                None => model.generate(&ids, count, |_, logits| argmax(logits)),
                Some(temperature) => {
                    let top_p = spec.get("top_p").and_then(Value::as_f64).unwrap_or(1.0);
                    let random = read_random(count)?;
                    model.generate(&ids, count, |step, logits| {
                        if temperature <= 0.0 {
                            argmax(logits)
                        } else {
                            sample_token(logits, temperature, top_p, random[step])
                        }
                    })
                }
            };
            Ok(json!(out))
        }
        other => bail!("Unknown command {other}"),
    }
}

fn main() {
    // You can use print statements as follows for debugging, they'll be visible when running tests.
    eprintln!("Logs from your program will appear here!");

    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 2 {
        eprintln!("usage: your_program.sh <command> [<args>...]");
        process::exit(1);
    }
    match run(&args) {
        Ok(value) => println!("{value}"),
        Err(err) => {
            eprintln!("error: {err:#}");
            process::exit(1);
        }
    }
}

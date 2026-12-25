//! Byte-level BPE tokenizer for the CodeCrafters "Build your own Tokenizer" challenge.

use std::collections::HashMap;
use std::env;
use std::fs;
use std::path::Path;

use anyhow::{Context, Result, anyhow, bail};
use fancy_regex::Regex;

const FIRST_MERGE_ID: u32 = 256;

/// GPT-2's split pattern, unchanged from tiktoken's r50k/gpt2 encoding.
const GPT2_PATTERN: &str =
    r"'(?:[sdmt]|ll|ve|re)| ?\p{L}++| ?\p{N}++| ?[^\s\p{L}\p{N}]++|\s++$|\s+(?!\S)|\s";

type Pair = (u32, u32);

/// Most frequent neighbouring pair; ties go to the pair that appears first.
/// HashMap iteration order is random, so first appearance is tracked separately.
fn top_pair(ids: &[u32]) -> Option<Pair> {
    let mut counts: HashMap<Pair, usize> = HashMap::new();
    let mut order: Vec<Pair> = Vec::new();
    for w in ids.windows(2) {
        let pair = (w[0], w[1]);
        let count = counts.entry(pair).or_insert(0);
        if *count == 0 {
            order.push(pair);
        }
        *count += 1;
    }
    let mut best = None;
    let mut best_count = 0;
    for pair in order {
        let count = counts[&pair];
        if count > best_count {
            best = Some(pair);
            best_count = count;
        }
    }
    best
}

/// Replaces non-overlapping occurrences of `pair`, scanning left to right.
fn merge(ids: &[u32], pair: Pair, new_id: u32) -> Vec<u32> {
    let mut out = Vec::with_capacity(ids.len());
    let mut i = 0;
    while i < ids.len() {
        if i + 1 < ids.len() && ids[i] == pair.0 && ids[i + 1] == pair.1 {
            out.push(new_id);
            i += 2;
        } else {
            out.push(ids[i]);
            i += 1;
        }
    }
    out
}

fn bytes_to_ids(data: &[u8]) -> Vec<u32> {
    data.iter().map(|&b| u32::from(b)).collect()
}

fn train(data: &[u8], num_merges: usize) -> Vec<Pair> {
    let mut ids = bytes_to_ids(data);
    let mut merges = Vec::new();
    for i in 0..num_merges {
        let Some(pair) = top_pair(&ids) else { break };
        ids = merge(&ids, pair, FIRST_MERGE_ID + i as u32);
        merges.push(pair);
    }
    merges
}

fn merge_ranks(merges: &[Pair]) -> HashMap<Pair, u32> {
    let mut ranks = HashMap::with_capacity(merges.len());
    for (rank, &pair) in merges.iter().enumerate() {
        ranks.entry(pair).or_insert(rank as u32);
    }
    ranks
}

/// Applies learned merges by rank, earliest first, until none applies.
fn encode_ids(mut ids: Vec<u32>, ranks: &HashMap<Pair, u32>) -> Vec<u32> {
    while ids.len() >= 2 {
        let best = ids
            .windows(2)
            .filter_map(|w| ranks.get(&(w[0], w[1])).map(|&rank| (rank, (w[0], w[1]))))
            .min_by_key(|&(rank, _)| rank);
        let Some((rank, pair)) = best else { break };
        ids = merge(&ids, pair, FIRST_MERGE_ID + rank);
    }
    ids
}

fn gpt2_chunks<'t>(re: &Regex, text: &'t str) -> Result<Vec<&'t str>> {
    re.find_iter(text)
        .map(|m| m.map(|m| m.as_str()).map_err(|e| anyhow!("pretokenizer: {e}")))
        .collect()
}

fn gpt2_regex() -> Result<Regex> {
    Regex::new(GPT2_PATTERN).map_err(|e| anyhow!("compiling GPT-2 split pattern: {e}"))
}

fn encode(data: &[u8], merges: &[Pair], pretokenize: bool) -> Result<Vec<u32>> {
    let ranks = merge_ranks(merges);
    if !pretokenize {
        return Ok(encode_ids(bytes_to_ids(data), &ranks));
    }
    let re = gpt2_regex()?;
    let text = String::from_utf8_lossy(data);
    let mut out = Vec::new();
    for chunk in gpt2_chunks(&re, &text)? {
        out.extend(encode_ids(bytes_to_ids(chunk.as_bytes()), &ranks));
    }
    Ok(out)
}

fn decode(ids: &[u32], merges: &[Pair]) -> Result<String> {
    let mut vocab: Vec<Vec<u8>> = (0..=255u8).map(|b| vec![b]).collect();
    for (i, &(a, b)) in merges.iter().enumerate() {
        let left = vocab.get(a as usize).ok_or_else(|| anyhow!("merge {i} uses unknown id {a}"))?;
        let right = vocab.get(b as usize).ok_or_else(|| anyhow!("merge {i} uses unknown id {b}"))?;
        vocab.push([left.as_slice(), right.as_slice()].concat());
    }
    let mut buf = Vec::new();
    for &id in ids {
        buf.extend_from_slice(vocab.get(id as usize).ok_or_else(|| anyhow!("unknown token id {id}"))?);
    }
    // from_utf8_lossy substitutes U+FFFD per Unicode's maximal subpart rule.
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

/// GPT-2's table that stores every byte as a printable character.
fn byte_to_unicode() -> Vec<String> {
    let mut extra = 0;
    (0u32..256)
        .map(|b| {
            let printable = (33..=126).contains(&b) || (161..=172).contains(&b) || (174..=255).contains(&b);
            let cp = if printable {
                b
            } else {
                extra += 1;
                255 + extra
            };
            char::from_u32(cp).expect("valid code point").to_string()
        })
        .collect()
}

/// Maps "left right" to its rank. Symbols never contain U+0020 (space is stored as Ġ).
fn load_gpt2_merges(path: &Path) -> Result<HashMap<String, usize>> {
    let text = fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    let mut lines = text.split('\n').peekable();
    if lines.peek().is_some_and(|l| l.starts_with("#version")) {
        lines.next();
    }
    let mut ranks = HashMap::new();
    for line in lines {
        let line = line.strip_suffix('\r').unwrap_or(line);
        if line.is_empty() {
            continue;
        }
        let (left, right) = line.split_once(' ').ok_or_else(|| anyhow!("bad merges.txt line {line:?}"))?;
        let next = ranks.len();
        ranks.entry(format!("{left} {right}")).or_insert(next);
    }
    Ok(ranks)
}

fn bpe_symbols(mut symbols: Vec<String>, ranks: &HashMap<String, usize>) -> Vec<String> {
    while symbols.len() >= 2 {
        let best = symbols
            .windows(2)
            .enumerate()
            .filter_map(|(i, w)| ranks.get(&format!("{} {}", w[0], w[1])).map(|&rank| (rank, i)))
            .min_by_key(|&(rank, _)| rank);
        let Some((_, index)) = best else { break };
        let (left, right) = (symbols[index].clone(), symbols[index + 1].clone());
        let mut merged = Vec::with_capacity(symbols.len());
        let mut i = 0;
        while i < symbols.len() {
            if i + 1 < symbols.len() && symbols[i] == left && symbols[i + 1] == right {
                merged.push(format!("{left}{right}"));
                i += 2;
            } else {
                merged.push(std::mem::take(&mut symbols[i]));
                i += 1;
            }
        }
        symbols = merged;
    }
    symbols
}

fn encode_gpt2(data: &[u8], vocab_dir: &Path) -> Result<Vec<u32>> {
    let vocab_path = vocab_dir.join("vocab.json");
    let vocab: HashMap<String, u32> = serde_json::from_str(
        &fs::read_to_string(&vocab_path).with_context(|| format!("reading {}", vocab_path.display()))?,
    )?;
    let ranks = load_gpt2_merges(&vocab_dir.join("merges.txt"))?;
    let table = byte_to_unicode();
    let re = gpt2_regex()?;
    let text = String::from_utf8_lossy(data);

    let mut cache: HashMap<&str, Vec<u32>> = HashMap::new();
    let mut out = Vec::new();
    for chunk in gpt2_chunks(&re, &text)? {
        if !cache.contains_key(chunk) {
            let symbols = chunk.bytes().map(|b| table[b as usize].clone()).collect();
            let ids = bpe_symbols(symbols, &ranks)
                .iter()
                .map(|piece| vocab.get(piece).copied().ok_or_else(|| anyhow!("token {piece:?} missing from vocab.json")))
                .collect::<Result<Vec<u32>>>()?;
            cache.insert(chunk, ids);
        }
        out.extend_from_slice(&cache[chunk]);
    }
    Ok(out)
}

fn read_text(path: &str) -> Result<String> {
    fs::read_to_string(path).with_context(|| format!("reading {path}"))
}

fn read_ids(path: &str) -> Result<Vec<u32>> {
    serde_json::from_str(&read_text(path)?).with_context(|| format!("parsing {path}"))
}

fn read_merges(path: &str) -> Result<Vec<Pair>> {
    serde_json::from_str(&read_text(path)?).with_context(|| format!("parsing {path}"))
}

fn flag<'a>(flags: &'a HashMap<String, String>, name: &str) -> Result<&'a str> {
    flags.get(name).map(String::as_str).ok_or_else(|| anyhow!("missing {name}"))
}

macro_rules! emit {
    ($value:expr) => {{
        println!("{}", serde_json::to_string(&$value)?);
        Ok(())
    }};
}

fn run() -> Result<()> {
    let args: Vec<String> = env::args().collect();
    if args.len() < 3 {
        bail!("usage: your_program.sh <command> <file> [--flag value ...]");
    }
    let (command, path) = (args[1].as_str(), args[2].as_str());
    let mut flags = HashMap::new();
    let mut rest = args[3..].iter();
    while let Some(name) = rest.next() {
        match rest.next() {
            Some(value) if name.starts_with("--") => {
                flags.insert(name.clone(), value.clone());
            }
            _ => bail!("unexpected argument {name}"),
        }
    }

    match command {
        "bytes" => emit!(bytes_to_ids(&fs::read(path)?)),
        "top-pair" => {
            let ids = read_ids(path)?;
            emit!(top_pair(&ids).ok_or_else(|| anyhow!("top-pair needs at least two ids"))?)
        }
        "merge" => {
            let spec = flag(&flags, "--pair")?;
            let (a, b) = spec.split_once(',').ok_or_else(|| anyhow!("--pair must look like 1,2"))?;
            let ids = read_ids(path)?;
            emit!(merge(&ids, (a.parse()?, b.parse()?), FIRST_MERGE_ID))
        }
        "train" => emit!(train(&fs::read(path)?, flag(&flags, "--num-merges")?.parse()?)),
        "encode" => {
            let data = fs::read(path)?;
            let ids = if let Some(dir) = flags.get("--vocab") {
                encode_gpt2(&data, Path::new(dir))?
            } else {
                let merges = read_merges(flag(&flags, "--merges")?)?;
                let pretokenize = flags.get("--pretokenize").is_some_and(|v| v == "gpt2");
                encode(&data, &merges, pretokenize)?
            };
            emit!(ids)
        }
        "decode" => {
            let ids = read_ids(path)?;
            let merges = read_merges(flag(&flags, "--merges")?)?;
            emit!(decode(&ids, &merges)?)
        }
        other => bail!("Unknown command {other}"),
    }
}

fn main() {
    if let Err(err) = run() {
        eprintln!("error: {err:#}");
        std::process::exit(1);
    }
}

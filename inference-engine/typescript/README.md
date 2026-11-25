# Inference Engine (TypeScript)

A TypeScript solution to the CodeCrafters
["Build Your Own Inference Engine"](https://app.codecrafters.io/courses/inference-engine/overview)
challenge: a GPT-2 inference engine written from scratch, with no ML framework.
It reads a `safetensors` file, runs the transformer and writes the next token IDs.

All 11 stages are implemented:

| # | Stage | Command |
|---|-------|---------|
| 1 | Read safetensors | `inspect model.safetensors` |
| 2 | Embed tokens | `embed model.safetensors ids.json` |
| 3-4 | Causal / multi-head attention | `attn model.safetensors config.json <layer> input.json` |
| 5-6 | Residual connections / transformer block | `block model.safetensors config.json <layer> input.json` |
| 7 | Logits | `logits model.safetensors config.json ids.json` |
| 8-11 | Greedy decode, sampling, KV cache, real GPT-2 | `generate model.safetensors config.json ids.json tokens.json` |

`generate` always uses a KV cache. When `tokens.json` has a `temperature`,
it samples with temperature and top-p, taking one random number per token from
stdin. Weights stay float32 as loaded, and all arithmetic is done in float64,
the same as the tester's oracle.

## Layout

- `app/main.ts`: CLI and command dispatch
- `app/safetensors.ts`: safetensors loader (reads the data into one aligned `ArrayBuffer`, with zero-copy typed-array views)
- `app/model.ts`: embeddings, attention with KV cache, block, logits, decode loop
- `app/sampling.ts`: argmax and temperature/top-p sampling

## Running locally

Requires `bun (1.3)`.

```sh
./your_program.sh generate model.safetensors config.json ids.json tokens.json
```

TypeScript is **not** an official language for this course (it supports Go, Python and Rust). This port follows the standard CodeCrafters TypeScript/Bun layout. The code uses only `node:fs` and erasable TypeScript syntax, so it also runs with `node app/main.ts` (Node >= 22.18).

To try it on GPT-2's real weights (548 MB), download them outside the repo:
`curl -L -o model.safetensors https://huggingface.co/openai-community/gpt2/resolve/main/model.safetensors`.
With `ids.json` = `[464, 3139, 286, 4881, 318]` and `tokens.json` = `{"count": 6}`,
the expected output is `[262, 3139, 286, 262, 4141, 2066]`.

Run `codecrafters submit` to test on CodeCrafters' servers. The shared local
runner is in `../tests/run_tests.sh`.

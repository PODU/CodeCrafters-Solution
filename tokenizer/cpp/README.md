# Build your own Tokenizer (C++)

A C++ solution to the CodeCrafters
["Build your own Tokenizer"](https://app.codecrafters.io/courses/tokenizer/overview)
challenge: a byte-level BPE tokenizer that trains merges, encodes and decodes
text, and reproduces GPT-2's token IDs from its `vocab.json` and `merges.txt`.

Status: passes all shared fixtures (see `../tests`).

## Stages

| # | Slug | Command |
|---|------|---------|
| 1 | kx8 | `bytes text.txt` – UTF-8 bytes as a JSON array |
| 2 | gk8 | `top-pair ids.json` – most frequent neighbouring pair, ties go to the first seen |
| 3 | fk3 | `merge ids.json --pair A,B` – replace the pair with ID 256 |
| 4 | ur9 | `train corpus.txt --num-merges N` – learn N merges (IDs 256, 257, ...) |
| 5 | kz6 | `encode text.txt --merges merges.json` – apply merges by rank |
| 6 | vg5 | `decode ids.json --merges merges.json` – IDs to a JSON string, invalid UTF-8 becomes U+FFFD (maximal subparts) |
| 7 | wl7 | `encode ... --pretokenize gpt2` – split with GPT-2's regex first |
| 8 | as1 | `encode text.txt --vocab gpt2` – GPT-2's exact IDs |

All output goes to stdout as JSON; logs go to stderr.

## Running

The code lives in `src/main.cpp`. With `cmake`, `vcpkg` (with `VCPKG_ROOT` set) and a C++23 compiler installed:

```sh
printf 'Hello world' > /tmp/text.txt
./your_program.sh bytes /tmp/text.txt
```

Pretokenization: PCRE2 (`PCRE2_UTF | PCRE2_UCP`) runs GPT-2's split pattern unchanged; nlohmann/json handles JSON.

## Tests

The shared fixtures and runner are in `../tests` (official tester fixtures plus
extra cases generated from the tester's reference tokenizer and `tiktoken`):

```sh
python ../tests/run_tests.py cpp
```

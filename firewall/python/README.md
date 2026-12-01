This is a complete Python solution to the
["Build your own Firewall" Challenge](https://codecrafters.io/challenges/firewall)
(all 11 stages).

```text
External client -> this firewall (127.0.0.1:8080) -> protected application (--origin)
                          |
                          +-----> ML attack detector (--detector)
```

It is an inbound web application firewall: a buffering reverse proxy that
cleans hop-by-hop headers, matches denylist terms against normalized inputs
(one-layer percent decoding, NFKC, case folding), scores weighted regex
signals, asks the detector for a score (200 ms total deadline, fail-open),
applies per-route thresholds, inspects JSON and form bodies within a byte
limit, withholds leaking responses, and enforces virtual patches.

It uses only the standard library. Outbound HTTP goes through a small
raw-socket client (`app/httpclient.py`), because `http.client` timeouts apply
per socket operation and cannot enforce one deadline across a trickled reply.

```sh
./your_program.sh --origin http://127.0.0.1:8081 --detector http://127.0.0.1:8082 --policy /path/to/policy.json
```

## Layout

| File | Contents |
| --- | --- |
| `app/main.py` | server, header cleanup, forwarding, response checks |
| `app/policy.py` | policy file model |
| `app/inspection.py` | target/query/body validation, inspection inputs, strict JSON |
| `app/decide.py` | denylist, heuristics, detector client, route decisions, virtual patches |
| `app/httpclient.py` | HTTP/1.1 client with an absolute deadline |
| `tests/test_firewall.py` | tests driven by the shared fixtures |

## Tests

```sh
uv run -m unittest discover -s tests   # uses ../tests/fixtures/cases.json when present
```

The port targets Python 3.14 (the CodeCrafters buildpack) and also runs on 3.12.

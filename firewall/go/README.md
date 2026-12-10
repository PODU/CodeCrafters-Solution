This is a complete Go solution to the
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

```sh
./your_program.sh --origin http://127.0.0.1:8081 --detector http://127.0.0.1:8082 --policy /path/to/policy.json
```

## Layout

| File | Contents |
| --- | --- |
| `app/main.go` | flags, server, header cleanup, forwarding, response checks |
| `app/policy.go` | policy file model |
| `app/inspect.go` | target/query/body validation, inspection inputs, strict JSON walker |
| `app/decide.go` | denylist, heuristics, route decisions, virtual patches |
| `app/detector.go` | detector client and score validation |
| `app/firewall_test.go` | tests driven by the shared fixtures |

## Tests

```sh
go test ./app    # uses ../tests/fixtures/cases.json when present, otherwise skips
```

The port needs Go 1.25 (the CodeCrafters buildpack) and `golang.org/x/text`
for NFKC and case folding. It uses no language features newer than Go 1.24.

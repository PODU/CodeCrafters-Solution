This is a complete TypeScript solution to the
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

> CodeCrafters publishes this course for Go and Python only. This port uses
> the standard CodeCrafters TypeScript layout (`bun-1.3`) and only `node:`
> modules, so it also runs on Node >= 22.18 with native type stripping
> (`node app/main.ts`).

```sh
./your_program.sh --origin http://127.0.0.1:8081 --detector http://127.0.0.1:8082 --policy /path/to/policy.json
```

## Layout

| File | Contents |
| --- | --- |
| `app/main.ts` | server, forwarding, firewall error responses |
| `app/policy.ts` | policy file model |
| `app/inspection.ts` | target/query/body validation, inspection inputs |
| `app/json.ts` | strict JSON parser that keeps duplicate keys and raw number text |
| `app/casefold.ts` | Unicode full case folding (JS has no `casefold()`) |
| `app/decide.ts` | denylist, heuristics, detector client, route decisions, virtual patches |
| `app/response.ts` | header cleanup and response-leak checks |
| `app/httpclient.ts` | raw-socket HTTP/1.1 client with an absolute deadline |
| `tests/firewall.test.ts` | tests driven by the shared fixtures |

## Tests

```sh
bun test                                   # or: node --test tests/firewall.test.ts
```

The tests use `../tests/fixtures/cases.json` when it is present and skip otherwise.

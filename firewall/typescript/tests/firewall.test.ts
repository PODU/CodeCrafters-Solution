// Logic tests driven by the shared fixtures in ../tests/fixtures/cases.json
// (override with FIREWALL_FIXTURES). Skipped when the file is absent, so the
// port stays a standalone repository.
//
//   bun test                      (CodeCrafters toolchain)
//   node --test tests/*.test.ts   (Node >= 22.18, native type stripping)

import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { evaluate, firstFailingPatch, parseScore } from "../app/decide.ts";
import { inspectionInputs, RequestError, Target } from "../app/inspection.ts";
import type { HeaderList } from "../app/inspection.ts";
import { cleanHeaders, leaks } from "../app/response.ts";
import { policyFromJson } from "../app/policy.ts";

const here = dirname(fileURLToPath(import.meta.url));
const path = process.env.FIREWALL_FIXTURES ?? join(here, "..", "..", "tests", "fixtures", "cases.json");
const present = existsSync(path);
const f: any = present ? JSON.parse(readFileSync(path, "utf8")) : {};

const bodyOf = (c: any): Buffer => (c.body_hex ? Buffer.from(c.body_hex, "hex") : Buffer.from(c.body ?? "", "utf8"));

/** Headers as node:http presents rawHeaders: values decoded as latin-1. */
const wire = (pairs: [string, string][] = []): HeaderList =>
  pairs.map(([name, value]) => [name, Buffer.from(value, "utf8").toString("latin1")]);

describe("shared fixtures", { skip: present ? false : `fixtures not found (${path})` }, () => {
  it("inspection inputs", () => {
    for (const c of f.inspection) {
      const policy = policyFromJson(c.policy);
      const body = bodyOf(c);
      let inputs: string[] | undefined;
      let rule: string | undefined;
      try {
        const target = new Target(Buffer.from(c.target, "latin1"));
        if (policy.inspection && body.length > policy.inspection.maxBodyBytes) {
          throw new RequestError(413, "body_too_large");
        }
        inputs = inspectionInputs(target, wire(c.headers), body, policy);
      } catch (error) {
        if (!(error instanceof RequestError)) throw error;
        rule = error.rule;
      }
      if (c.error) assert.equal(rule, c.error, c.name);
      else assert.deepEqual(inputs, c.inputs, c.name);
    }
  });

  it("decisions", async () => {
    for (const c of f.decisions) {
      const policy = policyFromJson(f.policies[c.policy]);
      const verdict = await evaluate(policy, async () => c.ml_score ?? undefined, c.path, c.inputs);
      assert.equal(verdict.rule ?? null, c.rule, c.name);
      assert.equal(verdict.score, c.score, c.name);
      assert.deepEqual([...verdict.signals].sort(), [...c.signals].sort(), c.name);
    }
  });

  it("detector scores", () => {
    for (const c of f.detector_scores) {
      assert.equal(parseScore(Buffer.from(c.body)) ?? null, c.score, c.body);
    }
  });

  it("response leaks", () => {
    const policy = policyFromJson({ response: { max_bytes: 65536, deny_patterns: f.response_patterns } });
    for (const c of f.response_leaks) {
      assert.equal(leaks(policy, bodyOf(c)), c.leak, c.body ?? c.body_hex);
    }
  });

  it("virtual patches", () => {
    const policy = policyFromJson({ virtual_patches: f.patch_policy });
    for (const c of f.virtual_patches) {
      const got = firstFailingPatch(policy, c.method, c.path, Buffer.from(c.body)) ?? null;
      assert.equal(got, c.rule, `${c.method} ${c.path} ${c.body}`);
    }
  });
});

describe("header cleanup", () => {
  it("drops nominated, hop-by-hop and X-WAF-* headers", () => {
    const headers: HeaderList = [
      ["Connection", "X-Origin-Hop, x-comma-hop"],
      ["connection", "X-Second-Hop"],
      ["X-Origin-Hop", "v"],
      ["X-Comma-Hop", "v"],
      ["x-second-hop", "v"],
      ["Keep-Alive", "timeout=5"],
      ["TE", "trailers"],
      ["X-WAF-Match", "forged"],
      ["x-WaF-Injected", "forged"],
      ["Set-Cookie", "a=1"],
      ["Set-Cookie", "b=2"],
    ];
    assert.deepEqual(cleanHeaders(headers), [["Set-Cookie", "a=1"], ["Set-Cookie", "b=2"]]);
  });
});

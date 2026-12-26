import { exchange } from "./httpclient.ts";
import { decodeUtf8Strict } from "./inspection.ts";
import { parseJson, parseStrictJson } from "./json.ts";
import { thresholdsFor } from "./policy.ts";
import type { Policy, VirtualPatch } from "./policy.ts";

export const DETECTOR_DEADLINE_MS = 200;

/** Request-side outcome plus the diagnostics reported to the client. */
export interface Verdict {
  rule?: string;
  heuristics: boolean;
  score: number;
  signals: string[];
  detectorStatus?: "ok" | "unavailable";
  mlScore: number;
}

export function verdictHeaders(verdict: Verdict): [string, string][] {
  const out: [string, string][] = [];
  if (verdict.heuristics) {
    out.push(["X-WAF-Score", String(verdict.score)]);
    if (verdict.signals.length > 0) out.push(["X-WAF-Signals", verdict.signals.join(",")]);
  }
  if (verdict.detectorStatus) {
    out.push(["X-WAF-Detector-Status", verdict.detectorStatus]);
    if (verdict.detectorStatus === "ok") out.push(["X-WAF-ML-Score", String(verdict.mlScore)]);
  }
  return out;
}

export function firstDenyMatch(policy: Policy, inputs: string[]): string | undefined {
  return policy.denylist.find((rule) => inputs.some((input) => input.includes(rule.term)))?.id;
}

/** Sum of weights of distinct signals matching any input. */
export function heuristicScore(policy: Policy, inputs: string[]): [number, string[]] {
  let score = 0;
  const fired: string[] = [];
  for (const signal of policy.heuristics!.signals) {
    if (inputs.some((input) => signal.pattern.test(input))) {
      score += signal.weight;
      fired.push(signal.id);
    }
  }
  return [score, fired];
}

/** Exactly one JSON object whose "score" is an integer from 0 to 100. */
export function parseScore(body: Buffer): number | undefined {
  try {
    const value = parseJson(decodeUtf8Strict(body));
    if (value.kind !== "object") return undefined;
    let score: string | undefined;
    value.keys.forEach((key, index) => {
      if (key === "score") {
        const member = value.values[index];
        score = member.kind === "number" ? member.text : undefined; // last one wins
      }
    });
    if (score === undefined || !/^-?\d+$/.test(score)) return undefined;
    const n = Number(score);
    return n >= 0 && n <= 100 ? n : undefined;
  } catch {
    return undefined;
  }
}

/** POST the inputs to <detector>/classify within one 200 ms deadline. */
export async function classify(detector: string, inputs: string[]): Promise<number | undefined> {
  try {
    const url = new URL(detector);
    const payload = Buffer.from(JSON.stringify({ inputs }), "utf8");
    const path = url.pathname.replace(/\/+$/, "") + "/classify";
    const head =
      `POST ${path} HTTP/1.1\r\nHost: ${url.host}\r\nContent-Type: application/json\r\n` +
      `Content-Length: ${payload.length}\r\nConnection: close\r\n\r\n`;
    const response = await exchange({
      host: url.hostname,
      port: Number(url.port || 80),
      request: Buffer.concat([Buffer.from(head, "latin1"), payload]),
      timeoutMs: DETECTOR_DEADLINE_MS,
    });
    return response.status === 200 ? parseScore(response.body) : undefined;
  } catch {
    return undefined;
  }
}

/** Scores inspection inputs; undefined means the detector is unavailable. */
export type Classifier = (inputs: string[]) => Promise<number | undefined>;

export async function evaluate(policy: Policy, classifier: Classifier, path: string, inputs: string[]): Promise<Verdict> {
  const verdict: Verdict = { rule: firstDenyMatch(policy, inputs), heuristics: false, score: 0, signals: [], mlScore: 0 };
  if (policy.heuristics) {
    verdict.heuristics = true;
    [verdict.score, verdict.signals] = heuristicScore(policy, inputs);
  }
  let mlOk = false;
  if (policy.classifier) {
    const score = await classifier(inputs);
    mlOk = score !== undefined;
    verdict.detectorStatus = mlOk ? "ok" : "unavailable";
    verdict.mlScore = score ?? 0;
  }
  if (verdict.rule) return verdict;
  if (mlOk && policy.decisions) {
    const t = thresholdsFor(policy, path);
    if (verdict.score >= t.heuristic_high) verdict.rule = "heuristic_high";
    else if (verdict.mlScore >= t.ml_high) verdict.rule = "ml_high";
    else if (verdict.mlScore >= t.ml_medium && verdict.score >= t.heuristic_medium) verdict.rule = "combined_scores";
    return verdict;
  }
  if (policy.heuristics && verdict.score >= policy.heuristics.threshold) verdict.rule = "heuristic_score";
  else if (mlOk && verdict.mlScore >= policy.classifier!.threshold) verdict.rule = "ml_score";
  return verdict;
}

export function firstFailingPatch(policy: Policy, method: string, path: string, body: Buffer): string | undefined {
  return policy.virtualPatches.find(
    (patch) => patch.method === method && patch.path === path && !patchAllows(patch, body),
  )?.id;
}

function patchAllows(patch: VirtualPatch, body: Buffer): boolean {
  try {
    const value = parseStrictJson(decodeUtf8Strict(body));
    if (value.kind !== "object") return false;
    const index = value.keys.indexOf(patch.argument);
    if (index < 0) return false;
    const argument = value.values[index];
    if (argument.kind !== "array" || argument.items.length === 0) return false;
    return argument.items.every((item) => item.kind === "string" && patch.allowed_values.includes(item.value));
  } catch {
    return false;
  }
}

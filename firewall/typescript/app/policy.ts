import { readFileSync } from "node:fs";

// Policy mirrors the JSON file passed with --policy. Every section is
// optional; undefined means "not configured" and keeps earlier behavior.

export interface Thresholds {
  ml_high: number;
  ml_medium: number;
  heuristic_high: number;
  heuristic_medium: number;
}

export interface Signal {
  id: string;
  pattern: RegExp;
  weight: number;
}

export interface VirtualPatch {
  id: string;
  method: string;
  path: string;
  argument: string;
  allowed_values: string[];
}

export interface Policy {
  mode: "block" | "log";
  denylist: { id: string; term: string }[];
  normalization: boolean;
  inspectHeaders: string[];
  heuristics?: { threshold: number; signals: Signal[] };
  classifier?: { threshold: number };
  decisions?: { default: Thresholds; routes: (Thresholds & { path: string })[] };
  inspection?: { maxBodyBytes: number };
  response?: { maxBytes: number; denyPatterns: RegExp[] };
  virtualPatches: VirtualPatch[];
}

/**
 * Patterns use the syntax shared by Go RE2 and Python re. Unicode mode keeps
 * "." and classes working on code points; fall back for patterns that the
 * stricter Unicode escape rules reject.
 */
export function compilePattern(source: string): RegExp {
  try {
    return new RegExp(source, "u");
  } catch {
    return new RegExp(source);
  }
}

export function loadPolicy(path: string | undefined): Policy {
  return policyFromJson(path ? JSON.parse(readFileSync(path, "utf8")) : {});
}

export function policyFromJson(data: any): Policy {
  const policy: Policy = {
    mode: data.mode === "log" ? "log" : "block",
    denylist: data.denylist ?? [],
    normalization: data.normalization === true,
    inspectHeaders: data.inspect_headers ?? [],
    virtualPatches: data.virtual_patches ?? [],
  };
  if (data.heuristics != null) {
    policy.heuristics = {
      threshold: data.heuristics.threshold,
      signals: (data.heuristics.signals ?? []).map(
        (signal: { id: string; pattern: string; weight: number }) => ({
          id: signal.id,
          pattern: compilePattern(signal.pattern),
          weight: signal.weight,
        }),
      ),
    };
  }
  if (data.classifier != null) policy.classifier = { threshold: data.classifier.threshold };
  if (data.decisions != null) {
    policy.decisions = { default: data.decisions.default, routes: data.decisions.routes ?? [] };
  }
  if (data.inspection != null) policy.inspection = { maxBodyBytes: data.inspection.max_body_bytes };
  if (data.response != null) {
    policy.response = {
      maxBytes: data.response.max_bytes,
      denyPatterns: (data.response.deny_patterns ?? []).map(compilePattern),
    };
  }
  return policy;
}

/** First route whose path equals the once-decoded request path exactly. */
export function thresholdsFor(policy: Policy, path: string): Thresholds {
  const decisions = policy.decisions!;
  return decisions.routes.find((route) => route.path === path) ?? decisions.default;
}

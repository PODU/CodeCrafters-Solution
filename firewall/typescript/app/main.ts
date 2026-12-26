// Inbound HTTP firewall: a reverse proxy that inspects requests and responses.
//
//   External client -> this firewall (127.0.0.1:8080) -> --origin
//                             |
//                             +-> --detector (ML scores)

import { STATUS_CODES } from "node:http";
import { parseArgs } from "node:util";

import { classify, evaluate, firstFailingPatch, verdictHeaders } from "./decide.ts";
import type { Verdict } from "./decide.ts";
import { exchange, headerOf, TooLarge } from "./httpclient.ts";
import { headerValue, inspectionInputs, invalid, RequestError, Target, tooLarge } from "./inspection.ts";
import type { HeaderList } from "./inspection.ts";
import { loadPolicy } from "./policy.ts";
import { cleanHeaders, leaks } from "./response.ts";
import type { Policy } from "./policy.ts";
import { serve } from "./server.ts";
import type { Reply, Request } from "./server.ts";

const ORIGIN_TIMEOUT_MS = 10_000;
class Firewall {
  origin: URL;
  detector: string;
  policy: Policy;

  constructor(origin: string, detector: string, policy: Policy) {
    this.origin = new URL(origin.replace(/\/+$/, ""));
    this.detector = detector.replace(/\/+$/, "");
    this.policy = policy;
  }

  send(reply: Reply, status: number, reason: string, headers: HeaderList, body: Buffer): void {
    reply.send(status, reason || STATUS_CODES[status] || "", [...headers, ["Connection", "close"]], body);
  }

  sendError(reply: Reply, status: number, rule: string, verdict?: Verdict): void {
    const body = Buffer.from(JSON.stringify({ error: { rule } }));
    const headers: HeaderList = [
      ["Content-Type", "application/json"],
      ["X-WAF-Match", rule],
      ...(verdict ? verdictHeaders(verdict) : []),
      ["Content-Length", String(body.length)],
    ];
    this.send(reply, status, STATUS_CODES[status] ?? "", headers, body);
  }

  /** Read the request body, rejecting oversized bodies without waiting. */
  readBody(req: Request, headers: HeaderList): Promise<Buffer> {
    const limit = this.policy.inspection?.maxBodyBytes;
    const declared = headerValue(headers, "Content-Length");
    if (declared !== undefined && !/^\d+$/.test(declared.trim())) return Promise.reject(invalid());
    if (limit !== undefined && declared !== undefined && Number(declared) > limit) {
      return Promise.reject(tooLarge());
    }
    return req.readBody(declared === undefined ? 0 : Number(declared)).catch(() => Promise.reject(invalid()));
  }

  async handle(req: Request, reply: Reply): Promise<void> {
    const { target: rawTarget, headers } = req;
    const q = rawTarget.indexOf(0x3f);
    if ((q < 0 ? rawTarget : rawTarget.subarray(0, q)).toString("latin1") === "/health") {
      this.send(reply, 200, "OK", [["Content-Type", "text/plain"], ["Content-Length", "3"]], Buffer.from("ok\n"));
      return;
    }
    let target: Target, body: Buffer, inputs: string[];
    try {
      target = new Target(rawTarget);
      body = await this.readBody(req, headers);
      inputs = inspectionInputs(target, headers, body, this.policy);
    } catch (error) {
      if (!(error instanceof RequestError)) throw error;
      this.sendError(reply, error.status, error.rule);
      return;
    }
    const verdict = await evaluate(this.policy, (values) => classify(this.detector, values), target.path, inputs);
    if (verdict.rule && this.policy.mode !== "log") {
      this.sendError(reply, 403, verdict.rule, verdict);
      return;
    }
    const patch = firstFailingPatch(this.policy, req.method, target.path, body);
    if (patch) {
      this.sendError(reply, 403, patch, verdict);
      return;
    }
    await this.forward(req, reply, rawTarget, headers, body, verdict);
  }

  async forward(
    req: Request,
    reply: Reply,
    rawTarget: Buffer,
    headers: HeaderList,
    body: Buffer,
    verdict: Verdict,
  ): Promise<void> {
    const upstream: HeaderList = [["Host", this.origin.host]];
    for (const [name, value] of cleanHeaders(headers)) {
      const lower = name.toLowerCase();
      if (lower !== "host" && lower !== "content-length") upstream.push([name, value]);
    }
    upstream.push(["Via", `${req.version} course-waf`]);
    if (body.length > 0 || headerValue(headers, "Content-Length") !== undefined) {
      upstream.push(["Content-Length", String(body.length)]);
    }
    upstream.push(["Connection", "close"]);
    const head = Buffer.concat([
      Buffer.from(`${req.method} `, "latin1"),
      rawTarget,
      Buffer.from(` HTTP/1.1\r\n${upstream.map(([n, v]) => `${n}: ${v}\r\n`).join("")}\r\n`, "latin1"),
    ]);
    const limit = this.policy.response?.maxBytes;
    let response;
    try {
      response = await exchange({
        host: this.origin.hostname,
        port: Number(this.origin.port || 80),
        request: Buffer.concat([head, body]),
        timeoutMs: ORIGIN_TIMEOUT_MS,
        maxBody: limit,
      });
    } catch (error) {
      this.sendError(reply, 502, error instanceof TooLarge ? "response_too_large" : "origin_unavailable", verdict);
      return;
    }
    if (this.policy.response && leaks(this.policy, response.body)) {
      this.sendError(reply, 403, "response_leak", verdict);
      return;
    }
    const out = cleanHeaders(response.headers).filter(([name]) => name.toLowerCase() !== "content-length");
    if (response.status === 304) {
      const length = headerOf(response, "Content-Length");
      if (length !== undefined && /^\d+$/.test(length)) out.push(["Content-Length", length]);
    } else if (response.status !== 204) {
      out.push(["Content-Length", String(response.body.length)]);
    }
    out.push(...verdictHeaders(verdict));
    if (verdict.rule) out.push(["X-WAF-Match", verdict.rule]); // log mode
    this.send(reply, response.status, response.reason, out, response.body);
  }
}

function main(): void {
  const { values } = parseArgs({
    options: { origin: { type: "string" }, detector: { type: "string" }, policy: { type: "string" } },
  });
  const firewall = new Firewall(values.origin ?? "http://127.0.0.1:8081", values.detector ?? "", loadPolicy(values.policy));
  const handle = (req: Request, reply: Reply) => {
    firewall.handle(req, reply).catch((error) => {
      console.error("internal error:", error);
      if (!reply.sent) firewall.sendError(reply, 502, "origin_unavailable");
      else reply.destroy();
    });
  };
  serve(8080, "127.0.0.1", handle, () => {
    console.error(`firewall listening on 127.0.0.1:8080, origin ${values.origin}`);
  });
}

main();

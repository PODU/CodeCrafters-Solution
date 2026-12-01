"""Inbound HTTP firewall: a reverse proxy that inspects requests and responses.

External client -> this firewall (127.0.0.1:8080) -> --origin
                          |
                          +-> --detector (ML scores)
"""

import argparse
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

from app import httpclient
from app.decide import classify, evaluate, first_failing_patch
from app.inspection import (
    RequestError,
    Target,
    inspection_inputs,
    invalid,
    json_strings,
    parse_json,
    too_large,
)
from app.policy import load_policy

ORIGIN_DEADLINE = 10.0
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
}


def clean_headers(headers):
    """Drop hop-by-hop headers, headers nominated by Connection, and X-WAF-*."""
    nominated = set()
    for name, value in headers:
        if name.lower() == "connection":
            nominated.update(token.strip().lower() for token in value.split(",") if token.strip())
    return [
        (name, value)
        for name, value in headers
        if name.lower() not in HOP_BY_HOP
        and name.lower() not in nominated
        and not name.lower().startswith("x-waf-")
    ]


def leaks(policy, body: bytes) -> bool:
    candidates = [body.decode("utf-8", "replace")]
    try:
        candidates.extend(json_strings(parse_json(candidates[0]), with_keys=True))
    except ValueError:
        pass  # not valid JSON: raw-text scan only
    return any(p.search(c) for p in policy.response_patterns for c in candidates)


class Firewall:
    def __init__(self, origin, detector, policy):
        self.origin = urlsplit(origin.rstrip("/"))
        self.detector = detector.rstrip("/")
        self.policy = policy


def make_handler(firewall: Firewall):
    policy = firewall.policy

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format, *args):
            pass

        def do_GET(self):
            self.handle_request()

        do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = do_GET

        def send(self, status, reason, headers, body: bytes):
            lines = [f"HTTP/1.1 {status} {reason}"]
            lines += [f"{name}: {value}" for name, value in headers]
            head = ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1", "replace")
            self.wfile.write(head + body)
            self.wfile.flush()

        def send_error_rule(self, status, rule, verdict=None, close=False):
            body = json.dumps({"error": {"rule": rule}}).encode()
            headers = [("Content-Type", "application/json"), ("X-WAF-Match", rule)]
            if verdict is not None:
                headers += verdict.headers()
            headers.append(("Content-Length", str(len(body))))
            if close:
                headers.append(("Connection", "close"))
                self.close_connection = True
            reason = {400: "Bad Request", 403: "Forbidden", 413: "Content Too Large",
                      415: "Unsupported Media Type", 502: "Bad Gateway"}.get(status, "Error")
            self.send(status, reason, headers, body)

        def handle_request(self):
            raw_target = self.path.encode("latin-1", "replace")
            if raw_target.partition(b"?")[0] == b"/health":
                self.read_body(None)
                self.send(200, "OK", [("Content-Type", "text/plain"), ("Content-Length", "3")], b"ok\n")
                return
            try:
                target = Target(raw_target)
                body = self.read_body(policy.max_body_bytes)
                inputs = inspection_inputs(target, self.headers, body, policy)
            except RequestError as error:
                self.send_error_rule(error.status, error.rule, close=True)
                return
            verdict = evaluate(policy, lambda values: classify(firewall.detector, values), target.path, inputs)
            if verdict.rule and policy.mode != "log":
                self.send_error_rule(403, verdict.rule, verdict)
                return
            patch = first_failing_patch(policy.virtual_patches, self.command, target.path, body)
            if patch:
                self.send_error_rule(403, patch, verdict)
                return
            self.forward(raw_target, body, verdict)

        def read_body(self, limit):
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                raise invalid() from None
            if length < 0:
                raise invalid()
            if limit is not None and length > limit:
                raise too_large()  # reject without waiting for the rest
            return self.rfile.read(length) if length else b""

        def forward(self, raw_target, body, verdict):
            origin = firewall.origin
            version = self.request_version.removeprefix("HTTP/") or "1.1"
            headers = [
                (name, value)
                for name, value in clean_headers(self.headers.items())
                if name.lower() not in ("host", "content-length")
            ]
            headers.insert(0, ("Host", origin.netloc))
            headers.append(("Via", f"{version} course-waf"))
            if body or self.headers.get("Content-Length") is not None:
                headers.append(("Content-Length", str(len(body))))
            headers.append(("Connection", "close"))
            head = self.command.encode() + b" " + raw_target + b" HTTP/1.1\r\n"
            head += b"".join(
                name.encode("latin-1") + b": " + value.encode("latin-1", "replace") + b"\r\n"
                for name, value in headers
            )
            limit = policy.response_max_bytes
            try:
                response = httpclient.exchange(
                    origin.hostname,
                    origin.port or 80,
                    head + b"\r\n" + body,
                    time.monotonic() + ORIGIN_DEADLINE,
                    max_body=limit,
                )
            except httpclient.TooLarge:
                self.send_error_rule(502, "response_too_large", verdict)
                return
            except httpclient.Truncated:
                self.send_error_rule(502, "origin_unavailable", verdict)
                return
            if limit is not None and len(response.body) > limit:
                self.send_error_rule(502, "response_too_large", verdict)
                return
            if policy.response and leaks(policy, response.body):
                self.send_error_rule(403, "response_leak", verdict)
                return

            out = [(n, v) for n, v in clean_headers(response.headers) if n.lower() != "content-length"]
            if response.status == 304:
                length = response.header("Content-Length")
                if length is not None and length.isdigit():
                    out.append(("Content-Length", length))
            elif response.status != 204:
                out.append(("Content-Length", str(len(response.body))))
            out += verdict.headers()
            if verdict.rule:
                out.append(("X-WAF-Match", verdict.rule))  # log mode
            self.send(response.status, response.reason, out, response.body)

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--origin", required=True)
    parser.add_argument("--detector", default="")
    parser.add_argument("--policy", default="")
    args = parser.parse_args()

    firewall = Firewall(args.origin, args.detector, load_policy(args.policy))
    server = ThreadingHTTPServer(("127.0.0.1", 8080), make_handler(firewall))
    server.daemon_threads = True
    print(f"firewall listening on 127.0.0.1:8080, origin {args.origin}", file=sys.stderr)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()

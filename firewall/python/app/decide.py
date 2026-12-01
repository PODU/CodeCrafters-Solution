"""Detection decisions: denylist, heuristics, ML detector and route thresholds."""

import json
import time
from dataclasses import dataclass, field
from urllib.parse import urlsplit

from app import httpclient
from app.inspection import parse_strict_json, Pairs

DETECTOR_DEADLINE = 0.2  # seconds, for the complete detector exchange


@dataclass
class Verdict:
    rule: str | None = None
    heuristics: bool = False
    score: int = 0
    signals: list = field(default_factory=list)
    detector_status: str | None = None  # "ok" / "unavailable"
    ml_score: int = 0

    def headers(self):
        out = []
        if self.heuristics:
            out.append(("X-WAF-Score", str(self.score)))
            if self.signals:
                out.append(("X-WAF-Signals", ",".join(self.signals)))
        if self.detector_status:
            out.append(("X-WAF-Detector-Status", self.detector_status))
            if self.detector_status == "ok":
                out.append(("X-WAF-ML-Score", str(self.ml_score)))
        return out


def first_deny_match(denylist, inputs):
    for rule_id, term in denylist:
        if any(term in value for value in inputs):
            return rule_id
    return None


def heuristic_score(signals, inputs):
    score, fired = 0, []
    for signal in signals:
        if any(signal.pattern.search(value) for value in inputs):
            score += signal.weight
            fired.append(signal.id)
    return score, fired


def parse_score(body: bytes):
    """Exactly one JSON object whose "score" is an integer from 0 to 100."""
    try:
        reply = json.loads(body.decode("utf-8"), parse_constant=_reject)
    except (ValueError, UnicodeDecodeError):
        return None
    if not isinstance(reply, dict):
        return None
    score = reply.get("score")
    if type(score) is not int or not 0 <= score <= 100:
        return None
    return score


def _reject(name):
    raise ValueError(name)


def classify(detector: str, inputs: list):
    """POST the inputs to <detector>/classify; None means unavailable."""
    deadline = time.monotonic() + DETECTOR_DEADLINE
    url = urlsplit(detector)
    payload = json.dumps({"inputs": inputs}).encode("utf-8")
    path = url.path.rstrip("/") + "/classify"
    request = (
        f"POST {path} HTTP/1.1\r\nHost: {url.netloc}\r\n"
        f"Content-Type: application/json\r\nContent-Length: {len(payload)}\r\n"
        "Connection: close\r\n\r\n"
    ).encode("latin-1") + payload
    try:
        response = httpclient.exchange(url.hostname, url.port or 80, request, deadline)
    except (httpclient.Truncated, httpclient.TooLarge):
        return None
    if response.status != 200:
        return None
    return parse_score(response.body)


def evaluate(policy, classifier, path, inputs) -> Verdict:
    """classifier(inputs) returns a 0-100 score, or None when unavailable."""
    verdict = Verdict(rule=first_deny_match(policy.denylist, inputs))
    if policy.heuristics:
        verdict.heuristics = True
        verdict.score, verdict.signals = heuristic_score(policy.signals, inputs)
    ml_ok = False
    if policy.classifier:
        score = classifier(inputs)
        ml_ok = score is not None
        verdict.detector_status = "ok" if ml_ok else "unavailable"
        verdict.ml_score = score or 0
    if verdict.rule:
        return verdict
    if ml_ok and policy.default_thresholds is not None:
        t = policy.thresholds_for(path)
        if verdict.score >= t.heuristic_high:
            verdict.rule = "heuristic_high"
        elif verdict.ml_score >= t.ml_high:
            verdict.rule = "ml_high"
        elif verdict.ml_score >= t.ml_medium and verdict.score >= t.heuristic_medium:
            verdict.rule = "combined_scores"
        return verdict
    if policy.heuristics and verdict.score >= policy.heuristic_threshold:
        verdict.rule = "heuristic_score"
    elif ml_ok and verdict.ml_score >= policy.classifier_threshold:
        verdict.rule = "ml_score"
    return verdict


def first_failing_patch(patches, method, path, body: bytes):
    for patch in patches:
        if patch.method == method and patch.path == path and not _patch_allows(patch, body):
            return patch.id
    return None


def _patch_allows(patch, body: bytes) -> bool:
    try:
        value = parse_strict_json(body.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return False
    if not isinstance(value, Pairs):
        return False
    argument = dict(value).get(patch.argument)
    if type(argument) is not list or not argument:
        return False
    return all(isinstance(item, str) and item in patch.allowed_values for item in argument)

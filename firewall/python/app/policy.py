"""Policy loading. Every section is optional; None means "not configured"."""

import json
import re
from dataclasses import dataclass, field


@dataclass
class Signal:
    id: str
    pattern: re.Pattern
    weight: int


@dataclass
class Thresholds:
    ml_high: int
    ml_medium: int
    heuristic_high: int
    heuristic_medium: int

    @classmethod
    def from_json(cls, data):
        return cls(
            data["ml_high"],
            data["ml_medium"],
            data["heuristic_high"],
            data["heuristic_medium"],
        )


@dataclass
class VirtualPatch:
    id: str
    method: str
    path: str
    argument: str
    allowed_values: list


@dataclass
class Policy:
    mode: str = "block"
    denylist: list = field(default_factory=list)  # [(id, term)]
    normalization: bool = False
    inspect_headers: list = field(default_factory=list)
    heuristic_threshold: int | None = None
    signals: list = field(default_factory=list)
    classifier_threshold: int | None = None
    default_thresholds: Thresholds | None = None
    route_thresholds: list = field(default_factory=list)  # [(path, Thresholds)]
    max_body_bytes: int | None = None
    response_max_bytes: int | None = None
    response_patterns: list = field(default_factory=list)
    virtual_patches: list = field(default_factory=list)

    @property
    def heuristics(self):
        return self.heuristic_threshold is not None

    @property
    def classifier(self):
        return self.classifier_threshold is not None

    @property
    def inspection(self):
        return self.max_body_bytes is not None

    @property
    def response(self):
        return self.response_max_bytes is not None

    def thresholds_for(self, path):
        for route_path, thresholds in self.route_thresholds:
            if route_path == path:
                return thresholds
        return self.default_thresholds


def load_policy(path):
    data = {}
    if path:
        with open(path, "rb") as handle:
            data = json.loads(handle.read().decode("utf-8"))
    return policy_from_dict(data)


def policy_from_dict(data):
    policy = Policy()
    policy.mode = data.get("mode") or "block"
    policy.denylist = [(rule["id"], rule["term"]) for rule in data.get("denylist") or []]
    policy.normalization = bool(data.get("normalization", False))
    policy.inspect_headers = list(data.get("inspect_headers") or [])
    if data.get("heuristics") is not None:
        heuristics = data["heuristics"]
        policy.heuristic_threshold = heuristics.get("threshold", 0)
        policy.signals = [
            Signal(s["id"], re.compile(s["pattern"]), s["weight"])
            for s in heuristics.get("signals") or []
        ]
    if data.get("classifier") is not None:
        policy.classifier_threshold = data["classifier"].get("threshold", 0)
    if data.get("decisions") is not None:
        decisions = data["decisions"]
        policy.default_thresholds = Thresholds.from_json(decisions["default"])
        policy.route_thresholds = [
            (route["path"], Thresholds.from_json(route)) for route in decisions.get("routes") or []
        ]
    if data.get("inspection") is not None:
        policy.max_body_bytes = data["inspection"]["max_body_bytes"]
    if data.get("response") is not None:
        response = data["response"]
        policy.response_max_bytes = response["max_bytes"]
        policy.response_patterns = [re.compile(p) for p in response.get("deny_patterns") or []]
    policy.virtual_patches = [
        VirtualPatch(p["id"], p["method"], p["path"], p["argument"], list(p["allowed_values"]))
        for p in data.get("virtual_patches") or []
    ]
    return policy

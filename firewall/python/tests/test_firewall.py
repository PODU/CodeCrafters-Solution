"""Logic tests driven by the shared fixtures in ../tests/fixtures/cases.json.

Override the location with FIREWALL_FIXTURES. Skipped when the file is absent,
so the port stays a standalone repository.

    uv run -m unittest discover -s tests      (or: python -m unittest discover -s tests)
"""

import email.message
import json
import os
import pathlib
import unittest

from app.decide import evaluate, first_failing_patch, parse_score
from app.inspection import RequestError, Target, inspection_inputs
from app.main import clean_headers, leaks
from app.policy import VirtualPatch, policy_from_dict

ROOT = pathlib.Path(__file__).resolve().parents[1]
FIXTURES = pathlib.Path(
    os.environ.get("FIREWALL_FIXTURES") or ROOT.parent / "tests" / "fixtures" / "cases.json"
)


def load():
    if not FIXTURES.exists():
        raise unittest.SkipTest(f"shared fixtures not found ({FIXTURES}); set FIREWALL_FIXTURES")
    return json.loads(FIXTURES.read_text(encoding="utf-8"))


def body_of(case):
    if "body_hex" in case:
        return bytes.fromhex(case["body_hex"])
    return case.get("body", "").encode("utf-8")


def wire_headers(pairs):
    """Headers as http.server presents them: values decoded as latin-1."""
    message = email.message.Message()
    for name, value in pairs:
        message[name] = value.encode("utf-8").decode("latin-1")
    return message


class SharedFixtures(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.f = load()

    def test_inspection_inputs(self):
        for case in self.f["inspection"]:
            with self.subTest(case["name"]):
                policy = policy_from_dict(case["policy"])
                body = body_of(case)
                try:
                    target = Target(case["target"].encode("latin-1"))
                    if policy.inspection and len(body) > policy.max_body_bytes:
                        raise RequestError(413, "body_too_large")
                    inputs = inspection_inputs(target, wire_headers(case.get("headers", [])), body, policy)
                except RequestError as error:
                    self.assertEqual(case.get("error"), error.rule)
                    continue
                self.assertNotIn("error", case, f"expected {case.get('error')}, got {inputs}")
                self.assertEqual(case["inputs"], inputs)

    def test_decisions(self):
        for case in self.f["decisions"]:
            with self.subTest(case["name"]):
                policy = policy_from_dict(self.f["policies"][case["policy"]])
                verdict = evaluate(policy, lambda _inputs: case.get("ml_score"), case["path"], case["inputs"])
                self.assertEqual(case["rule"], verdict.rule)
                self.assertEqual(case["score"], verdict.score)
                self.assertEqual(sorted(case["signals"]), sorted(verdict.signals))

    def test_detector_scores(self):
        for case in self.f["detector_scores"]:
            with self.subTest(case["body"]):
                self.assertEqual(case["score"], parse_score(case["body"].encode()))

    def test_response_leaks(self):
        policy = policy_from_dict(
            {"response": {"max_bytes": 65536, "deny_patterns": self.f["response_patterns"]}}
        )
        for case in self.f["response_leaks"]:
            with self.subTest(case.get("body") or case.get("body_hex")):
                self.assertEqual(case["leak"], leaks(policy, body_of(case)))

    def test_virtual_patches(self):
        patches = [
            VirtualPatch(p["id"], p["method"], p["path"], p["argument"], p["allowed_values"])
            for p in self.f["patch_policy"]
        ]
        for case in self.f["virtual_patches"]:
            with self.subTest(f"{case['method']} {case['path']} {case['body']}"):
                got = first_failing_patch(patches, case["method"], case["path"], case["body"].encode())
                self.assertEqual(case["rule"], got)


class HeaderCleanup(unittest.TestCase):
    def test_connection_nominations_and_reserved_prefix(self):
        headers = [
            ("Connection", "X-Origin-Hop, x-comma-hop"),
            ("connection", "X-Second-Hop"),
            ("X-Origin-Hop", "v"),
            ("X-Comma-Hop", "v"),
            ("x-second-hop", "v"),
            ("Keep-Alive", "timeout=5"),
            ("TE", "trailers"),
            ("X-WAF-Match", "forged"),
            ("x-WaF-Injected", "forged"),
            ("Set-Cookie", "a=1"),
            ("Set-Cookie", "b=2"),
        ]
        self.assertEqual([("Set-Cookie", "a=1"), ("Set-Cookie", "b=2")], clean_headers(headers))


if __name__ == "__main__":
    unittest.main()

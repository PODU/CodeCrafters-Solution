"""
Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
"""

import json
import re
import time
import urllib.error
import urllib.request

from app.tools import to_json

MODEL = "anthropic/claude-haiku-4.5"
ATTEMPTS = 3
TIMEOUT_SECONDS = 180


class _NoRedirects(urllib.request.HTTPRedirectHandler):
    """A redirect is reported as its status, not followed, as java.net.http does by default."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class ChatClient:
    def __init__(self, base_url: str, api_key: str):
        self.endpoint = re.sub(r"/+$", "", base_url) + "/chat/completions"
        self.api_key = api_key
        self.http = urllib.request.build_opener(_NoRedirects)

    def complete(self, messages: list, tools: list) -> dict:
        """Sends the conversation so far and returns the assistant's next message."""
        body = {"model": MODEL, "messages": messages}
        if tools:
            body["tools"] = tools
        data = to_json(body).encode("utf-8")

        last_failure = None
        for attempt in range(1, ATTEMPTS + 1):
            request = urllib.request.Request(
                self.endpoint,
                data=data,
                method="POST",
                headers={"Authorization": "Bearer " + self.api_key, "Content-Type": "application/json"},
            )
            status, text = self._send(request)
            # Rate limits and server hiccups are worth another try. Anything else is our mistake.
            if status == 429 or status >= 500:
                last_failure = OSError("model request failed with HTTP " + str(status) + ": " + text)
                time.sleep(attempt)
                continue
            if status != 200:
                raise OSError("model request failed with HTTP " + str(status) + ": " + text)
            reply = json.loads(text)
            # OpenRouter can report an error inside a 200 response.
            if isinstance(reply, dict) and reply.get("error") is not None:
                raise OSError("model returned an error: " + to_json(reply["error"]))
            choices = reply.get("choices") if isinstance(reply, dict) else None
            if not isinstance(choices, list) or not choices:
                raise OSError("model response has no choices: " + text)
            first = choices[0]
            message = first.get("message") if isinstance(first, dict) else None
            return message if isinstance(message, dict) else {}
        raise last_failure

    def _send(self, request: urllib.request.Request) -> tuple[int, str]:
        """The status and body of a response, whatever the status."""
        try:
            with self.http.open(request, timeout=TIMEOUT_SECONDS) as response:
                return response.status, response.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.read().decode("utf-8", errors="replace")

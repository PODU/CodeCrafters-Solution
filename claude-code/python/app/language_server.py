"""
Code navigation through the course's language server, using the supplied
LSPClient for transport. This class owns the document messages: which files
the server has open, and at which version.
"""

import os
import urllib.parse

from app.lsp_client import LSPClient
from app.tools import as_text, to_json

# The characters Java's Path.toUri() leaves unescaped in a file URI's path.
_URI_SAFE = "/-_.!~*'();:@&=+$,"


class LanguageServer:
    def __init__(self, client: LSPClient, configuration):
        self.client = client
        # ".py" -> "python", from the server's configuration.
        self.extension_to_language: dict[str, str] = {}
        # The version last sent for each open document, keyed by URI.
        self.open_documents: dict[str, int] = {}
        mapping = configuration.get("extensionToLanguage") if isinstance(configuration, dict) else None
        if isinstance(mapping, dict):
            for extension, language in mapping.items():
                self.extension_to_language[extension] = as_text(language)

    @staticmethod
    def connect_if_available() -> "LanguageServer | None":
        """Connects when the course transport is available (CODECRAFTERS_LSP_URL is set), otherwise returns None."""
        if os.environ.get("CODECRAFTERS_LSP_URL") is None:
            return None
        client = LSPClient()
        configuration = client.call("configuration", {})
        return LanguageServer(client, configuration)

    def navigate(self, operation: str, file: str, line: int, character: int) -> str:
        """
        Runs a definition or references lookup. line and character are one-based,
        as the tool advertises them; the protocol counts from zero. The server's
        answer is returned as it came, so the model sees the real URIs and ranges.
        """
        match operation:
            case "goToDefinition":
                method = "textDocument/definition"
            case "findReferences":
                method = "textDocument/references"
            case _:
                raise ValueError("unknown LSP operation: " + operation)
        if line < 1 or character < 1:
            raise ValueError("line and character are one-based, so both must be at least 1")
        uri = self._ensure_open(file)

        params = {
            "textDocument": {"uri": uri},
            "position": {"line": line - 1, "character": character - 1},
        }
        if method == "textDocument/references":
            # Include the definition itself, so the model sees every place that names the symbol.
            params["context"] = {"includeDeclaration": True}
        return to_json(self.client.request(method, params))

    def file_written(self, file: str, contents: str) -> None:
        """
        Tells the server a file changed on disk after a Write, so later lookups see
        the new code. Open documents get didChange with the next version; others are
        opened now with their new contents. Files the server doesn't handle are skipped.
        """
        language = self._language_of(file)
        if language is None:
            return
        uri = _uri_of(file)
        version = self.open_documents.get(uri)
        if version is None:
            self._open(uri, language, contents)
            return
        params = {
            "textDocument": {"uri": uri, "version": version + 1},
            # Full synchronization: the whole new text, with no range.
            "contentChanges": [{"text": contents}],
        }
        self.client.notify("textDocument/didChange", params)
        self.open_documents[uri] = version + 1

    def _ensure_open(self, file: str) -> str:
        """Sends didOpen with the file's current contents unless the server already has it. Returns its URI."""
        uri = _uri_of(file)
        if uri not in self.open_documents:
            language = self._language_of(file)
            if language is None:
                raise ValueError("the language server doesn't handle " + os.path.basename(file))
            try:
                with open(file, encoding="utf-8", newline="") as f:
                    text = f.read()
            except FileNotFoundError:
                raise OSError(file) from None  # reported as just the path, like Java's NoSuchFileException
            self._open(uri, language, text)
        return uri

    def _open(self, uri: str, language: str, text: str) -> None:
        params = {"textDocument": {"uri": uri, "languageId": language, "version": 1, "text": text}}
        self.client.notify("textDocument/didOpen", params)
        self.open_documents[uri] = 1  # only once the server has really received it

    def _language_of(self, file: str) -> str | None:
        name = os.path.basename(file)
        dot = name.rfind(".")
        return None if dot < 0 else self.extension_to_language.get(name[dot:])


def _uri_of(file: str) -> str:
    """file:///path, percent-encoded the way Java's Path.toUri() does it."""
    path = os.path.abspath(file).replace("\\", "/")
    if not path.startswith("/"):
        path = "/" + path  # a Windows drive path, C:/...
    if os.path.isdir(file) and not path.endswith("/"):
        path += "/"
    return "file://" + urllib.parse.quote(path, safe=_URI_SAFE)

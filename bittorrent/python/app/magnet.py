from dataclasses import dataclass
from urllib.parse import unquote_plus

_HASH_PREFIX = "urn:btih:"


@dataclass(frozen=True)
class Magnet:
    """A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>"""

    info_hash: bytes
    name: str | None
    tracker_url: str | None

    @staticmethod
    def parse(link: str) -> "Magnet":
        if not link.startswith("magnet:?"):
            raise ValueError(f"not a magnet link: {link}")
        info_hash = None
        name = None
        tracker = None
        for parameter in link[len("magnet:?"):].split("&"):
            key, equals, raw = parameter.partition("=")
            if not equals:
                continue
            value = unquote_plus(raw)
            match key:
                case "xt":
                    if value.startswith(_HASH_PREFIX):
                        info_hash = bytes.fromhex(value[len(_HASH_PREFIX):])
                case "dn":
                    name = value
                case "tr":
                    if tracker is None:  # we only use the first tracker
                        tracker = value
        if info_hash is None:
            raise ValueError("magnet link has no xt=urn:btih: info hash")
        return Magnet(info_hash, name, tracker)

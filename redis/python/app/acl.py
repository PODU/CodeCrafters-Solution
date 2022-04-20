"""Users, their passwords, and AUTH."""

import hashlib

from . import resp
from .errors import CommandError, WrongArgumentCount


class User:
    def __init__(self):
        self.no_password = False
        self.password_hashes: list = []


class Acl:
    def __init__(self):
        # Out of the box the default user needs no password, so everyone gets in.
        default_user = User()
        default_user.no_password = True
        self._users = {"default": default_user}

    def passwordless_login(self) -> bool:
        """Whether a brand new connection starts out logged in."""
        return self._users["default"].no_password

    def register(self, handlers: dict) -> None:
        handlers["ACL"] = self._acl
        handlers["AUTH"] = self._auth

    def _acl(self, client, args):
        subcommand = args[1].upper()
        if subcommand == "WHOAMI":
            return resp.bulk(client.username)
        if subcommand == "GETUSER":
            return self._describe(args[2])
        if subcommand == "SETUSER":
            user = self._users.setdefault(args[2], User())
            for rule in args[3:]:
                _apply(user, rule)
            return resp.OK
        raise CommandError("ERR unknown subcommand '%s'" % args[1])

    def _describe(self, name: str) -> bytes:
        user = self._users.get(name)
        if user is None:
            return resp.NULL_BULK
        return resp.array([
            resp.bulk("flags"), resp.bulk_array(["nopass"] if user.no_password else []),
            resp.bulk("passwords"), resp.bulk_array(user.password_hashes),
        ])

    def _auth(self, client, args):
        """AUTH password, or AUTH username password."""
        if len(args) < 2:
            raise WrongArgumentCount()
        name = args[1] if len(args) > 2 else "default"
        password = args[len(args) - 1]

        user = self._users.get(name)
        if user is None or not (user.no_password or _sha256(password) in user.password_hashes):
            return resp.error("WRONGPASS invalid username-password pair or user is disabled.")
        client.authenticated = True
        client.username = name
        return resp.OK


def _apply(user: User, rule: str) -> None:
    lowered = rule.lower()
    if rule.startswith(">"):
        user.password_hashes.append(_sha256(rule[1:]))
        user.no_password = False
    elif rule.startswith("<"):
        digest = _sha256(rule[1:])
        if digest in user.password_hashes:
            user.password_hashes.remove(digest)
    elif lowered == "nopass":
        user.no_password = True
        user.password_hashes.clear()
    elif lowered == "resetpass":
        user.no_password = False
        user.password_hashes.clear()
    elif lowered not in ("on", "off"):
        raise CommandError("ERR Error in ACL SETUSER modifier '%s': Syntax error" % rule)


def _sha256(text: str) -> str:
    # Like Redis, we only ever keep the hash of a password, never the password itself.
    return hashlib.sha256(resp.to_bytes(text)).hexdigest()

"""Commands about the server itself rather than any data."""

from . import resp
from .errors import CommandError


class ServerCommands:
    def __init__(self, config, replication):
        self._config = config
        self._replication = replication

    def register(self, handlers: dict) -> None:
        handlers["PING"] = self._ping
        handlers["ECHO"] = lambda client, args: resp.bulk(args[1])
        handlers["CONFIG"] = self._config_command
        handlers["INFO"] = lambda client, args: resp.bulk(self._replication.info())
        # redis-cli asks for command docs when it connects. An empty answer keeps it happy.
        handlers["COMMAND"] = lambda client, args: resp.EMPTY_ARRAY

    @staticmethod
    def _ping(client, args):
        if client.is_subscribed():
            return resp.bulk_array(["pong", args[1] if len(args) > 1 else ""])
        return resp.bulk(args[1]) if len(args) > 1 else resp.simple("PONG")

    def _config_command(self, client, args):
        if args[1].upper() != "GET":
            raise CommandError("ERR CONFIG subcommand '%s' isn't supported" % args[1])
        pairs = []
        for name in args[2:]:
            value = self._config.get(name)
            if value is not None:
                pairs += [name, value]
        return resp.bulk_array(pairs)

"""Routes each command to its handler, after the checks that apply to all of them."""

import os

from . import resp
from .acl import Acl
from .aof import Aof
from .bitmap_commands import BitmapCommands
from .client import Client
from .errors import CommandError, NotAnInteger, WrongArgumentCount
from .geo_commands import GeoCommands
from .list_commands import ListCommands
from .pubsub import PubSub
from .rdb import load_rdb, load_rdb_file
from .replication import Replication
from .server_commands import ServerCommands
from .sorted_set_commands import SortedSetCommands
from .stream_commands import StreamCommands
from .string_commands import StringCommands

# These change data, so they get copied to replicas and the AOF.
WRITES = frozenset({
    "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD",
    "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP",
})

ALLOWED_WHILE_SUBSCRIBED = frozenset({
    "SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET",
})


class Commands:
    def __init__(self, db, config):
        self.db = db
        self.config = config
        self.acl = Acl()
        self.replication = Replication(db, config)
        self._pubsub = PubSub()
        self._handlers: dict = {}
        self._aof = None
        # While replaying the AOF, writes must not be appended to it all over again.
        self._replaying = False

        ServerCommands(config, self.replication).register(self._handlers)
        StringCommands(db).register(self._handlers)
        BitmapCommands(db).register(self._handlers)
        ListCommands(db, self._record_write).register(self._handlers)
        StreamCommands(db).register(self._handlers)
        SortedSetCommands(db).register(self._handlers)
        GeoCommands(db).register(self._handlers)
        self._pubsub.register(self._handlers)
        self.acl.register(self._handlers)
        self.replication.register(self._handlers)

    def restore_persisted_data(self) -> None:
        """Loads the AOF when it's switched on, and the RDB snapshot otherwise."""
        if self.config.append_only:
            replayer = Client(None, True)
            self._replaying = True

            def replay(command):
                with self.db.lock:
                    self._execute(replayer, command)

            self._aof = Aof.open(self.config, replay)
            self._replaying = False
        else:
            with self.db.lock:
                load_rdb_file(os.path.join(self.config.get("dir"), self.config.get("dbfilename")), self.db)

    def load_snapshot(self, snapshot: bytes) -> None:
        with self.db.lock:
            load_rdb(snapshot, self.db)

    def handle(self, client, args: list):
        """Returns the encoded reply, or None when nothing should be sent back."""
        name = args[0].upper()

        if not client.authenticated and name != "AUTH":
            return resp.error("NOAUTH Authentication required.")
        if client.is_subscribed() and name not in ALLOWED_WHILE_SUBSCRIBED:
            return resp.error("ERR Can't execute '%s': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET"
                              " are allowed in this context" % args[0].lower())

        if name == "MULTI":
            if client.in_transaction():
                return resp.error("ERR MULTI calls can not be nested")
            client.queued_commands = []
            client.transaction_rejected = False
            return resp.OK
        if name == "EXEC":
            return self._exec(client)
        if name == "DISCARD":
            if not client.in_transaction():
                return resp.error("ERR DISCARD without MULTI")
            client.queued_commands = None
            client.watched_versions.clear()
            return resp.OK
        if name == "WATCH":
            return self._watch(client, args)
        if name == "UNWATCH":
            client.watched_versions.clear()
            return resp.OK

        if client.in_transaction():
            if name not in self._handlers:
                # Redis refuses the whole transaction once a command in it can't even be queued.
                client.transaction_rejected = True
                return resp.error("ERR unknown command '%s'" % args[0])
            client.queued_commands.append(args)
            return resp.simple("QUEUED")
        with self.db.lock:
            return self._execute(client, args)

    def execute_from_master(self, master, args: list) -> None:
        """Commands from our master: no auth, no transactions, and no reply."""
        with self.db.lock:
            self._execute(master, args)

    def disconnected(self, client) -> None:
        with self.db.lock:
            self._pubsub.unsubscribe_all(client)
            self.replication.forget(client)

    def _watch(self, client, args):
        if client.in_transaction():
            return resp.error("ERR WATCH inside MULTI is not allowed")
        if len(args) < 2:
            return resp.error("ERR wrong number of arguments for 'watch' command")
        with self.db.lock:
            for key in args[1:]:
                client.watched_versions[key] = self.db.version(key)
        return resp.OK

    def _exec(self, client):
        if not client.in_transaction():
            return resp.error("ERR EXEC without MULTI")
        queued = client.queued_commands
        client.queued_commands = None
        if client.transaction_rejected:
            client.watched_versions.clear()
            return resp.error("EXECABORT Transaction discarded because of previous errors.")

        with self.db.lock:
            # Any change to a watched key since WATCH, even setting it back to the
            # same value, means the transaction was built on stale data.
            stale = any(self.db.version(key) != version for key, version in client.watched_versions.items())
            client.watched_versions.clear()
            if stale:
                return resp.NULL_ARRAY

            replies = []
            for command in queued:
                reply = self._execute(client, command)
                replies.append(resp.NULL_BULK if reply is None else reply)
            return resp.array(replies)

    def _execute(self, client, args: list):
        """Runs a single command. The caller must hold the database lock."""
        name = args[0].upper()
        handler = self._handlers.get(name)
        if handler is None:
            return resp.error("ERR unknown command '%s'" % args[0])

        try:
            reply = handler(client, args)
        except CommandError as e:
            return resp.error(e.message)
        except (IndexError, WrongArgumentCount):
            return resp.error("ERR wrong number of arguments for '%s' command" % name.lower())
        except NotAnInteger:
            return resp.error("ERR value is not an integer or out of range")

        if name in WRITES and not resp.is_error(reply):
            self._record_write(args)
        return reply

    def _record_write(self, command: list) -> None:
        """Hands a write to the AOF and to any replicas."""
        if self._replaying:
            return
        if self._aof is not None:
            self._aof.append(command)
        self.replication.propagate(command)

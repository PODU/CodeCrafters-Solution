"""The master's side of replication: handshakes, forwarding writes, and WAIT."""

import base64

from . import resp
from .database import now_millis
from .parsing import parse_int, parse_long

REPLICATION_ID = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

# A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
EMPTY_SNAPSHOT = base64.b64decode(
    "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==")

GET_ACK = resp.bulk_array(["REPLCONF", "GETACK", "*"])


class Replication:
    def __init__(self, db, config):
        self._db = db
        self._is_replica = config.replica_of is not None
        self._replicas: list = []
        # How many bytes we've streamed to replicas since starting up.
        self._offset = 0

    def register(self, handlers: dict) -> None:
        handlers["REPLCONF"] = self._replconf
        handlers["PSYNC"] = self._psync
        handlers["WAIT"] = self._wait

    def info(self) -> str:
        return ("# Replication\r\n"
                "role:%s\r\n"
                "connected_slaves:%d\r\n"
                "master_replid:%s\r\n"
                "master_repl_offset:%d\r\n"
                % ("slave" if self._is_replica else "master", len(self._replicas), REPLICATION_ID, self._offset))

    def _replconf(self, client, args):
        if args[1].upper() == "ACK":
            # A replica answering our GETACK. WAIT might be waiting for exactly this.
            client.acknowledged_offset = parse_long(args[2])
            self._db.notify_all()
            return None
        return resp.OK  # listening-port and capa are only informational

    def _psync(self, client, args):
        """We always do a full resync: say so, then send the whole (empty) snapshot."""
        self._replicas.append(client)
        return (resp.simple("FULLRESYNC %s %d" % (REPLICATION_ID, self._offset))
                + b"$%d\r\n" % len(EMPTY_SNAPSHOT) + EMPTY_SNAPSHOT)

    def propagate(self, command: list) -> None:
        if not self._replicas:
            return
        encoded = resp.bulk_array(command)
        for replica in self._replicas:
            replica.send(encoded)
        self._offset += len(encoded)

    def forget(self, client) -> None:
        if client in self._replicas:
            self._replicas.remove(client)

    def _wait(self, client, args):
        """WAIT numreplicas timeout: how many replicas have everything we've sent so far?"""
        wanted = parse_int(args[1])
        timeout_millis = parse_long(args[2])

        # Nothing's been written yet, so every replica is trivially up to date.
        if self._offset == 0 or not self._replicas:
            return resp.integer(len(self._replicas))

        target = self._offset
        for replica in self._replicas:
            replica.send(GET_ACK)
        self._offset += len(GET_ACK)

        deadline = None if timeout_millis == 0 else now_millis() + timeout_millis
        while self._caught_up(target) < wanted:
            if deadline is None:
                self._db.wait(None)
            else:
                remaining = deadline - now_millis()
                if remaining <= 0:
                    break
                self._db.wait(remaining)
        return resp.integer(self._caught_up(target))

    def _caught_up(self, target: int) -> int:
        return sum(1 for replica in self._replicas if replica.acknowledged_offset >= target)


def is_get_ack(command: list) -> bool:
    return len(command) >= 2 and command[0].upper() == "REPLCONF" and command[1].upper() == "GETACK"

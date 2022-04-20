"""Pub/sub: SUBSCRIBE, UNSUBSCRIBE and PUBLISH."""

from . import resp
from .errors import WrongArgumentCount


class PubSub:
    def __init__(self):
        # Channel name to an ordered set (a dict) of the clients listening on it.
        self._subscribers: dict = {}

    def register(self, handlers: dict) -> None:
        handlers["SUBSCRIBE"] = self._subscribe
        handlers["UNSUBSCRIBE"] = self._unsubscribe
        handlers["PUBLISH"] = self._publish

    def _subscribe(self, client, args):
        """One confirmation per channel, all sent back together."""
        channels = args[1:]
        if not channels:
            raise WrongArgumentCount()
        confirmations = []
        for channel in channels:
            client.channels[channel] = None
            self._subscribers.setdefault(channel, {})[client] = None
            confirmations.append(_confirmation("subscribe", channel, client))
        return b"".join(confirmations)

    def _unsubscribe(self, client, args):
        # With no channels named, it means every channel we're in.
        channels = args[1:] if len(args) > 1 else list(client.channels)
        if not channels:
            return resp.array([resp.bulk("unsubscribe"), resp.NULL_BULK, resp.integer(0)])
        confirmations = []
        for channel in channels:
            self._leave(client, channel)
            confirmations.append(_confirmation("unsubscribe", channel, client))
        return b"".join(confirmations)

    def _publish(self, client, args):
        channel = args[1]
        listeners = list(self._subscribers.get(channel, {}))
        message = resp.bulk_array(["message", channel, args[2]])
        for listener in listeners:
            listener.send(message)
        return resp.integer(len(listeners))

    def unsubscribe_all(self, client) -> None:
        for channel in list(client.channels):
            self._leave(client, channel)

    def _leave(self, client, channel: str) -> None:
        client.channels.pop(channel, None)
        listeners = self._subscribers.get(channel)
        if listeners is not None:
            listeners.pop(client, None)
            if not listeners:
                del self._subscribers[channel]


def _confirmation(kind: str, channel: str, client) -> bytes:
    return resp.array([resp.bulk(kind), resp.bulk(channel), resp.integer(len(client.channels))])

"""Exceptions a command handler can raise. The router turns each into an error reply."""


class CommandError(Exception):
    """The message goes back to the client as an error reply."""

    def __init__(self, message: str):
        super().__init__(message)
        self.message = message

    @staticmethod
    def wrong_type() -> "CommandError":
        return CommandError("WRONGTYPE Operation against a key holding the wrong kind of value")


class WrongArgumentCount(Exception):
    """Too few (or an unbalanced number of) arguments."""


class NotAnInteger(Exception):
    """A number argument that doesn't parse."""

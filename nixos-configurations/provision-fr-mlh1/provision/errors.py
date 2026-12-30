"""Why a piece of work stops."""


class Refused(Exception):
    """A human has to look at it."""


class Full(Exception):
    """There is no room for it: the student is told, and asks for something smaller."""

#!/usr/bin/env python3
"""Canonical JGiven version grammar and ordering.

Grammar::

    <major>.<minor>.<patch>[-<identifier>(.<identifier>|-<identifier>)*]

- three numeric components; leading zeros are allowed (1.00.1 is valid)
- an optional "-" separated pre-release suffix
- identifiers are ASCII alphanumeric and separated by "." or "-"
- no leading "v", no underscores, no empty identifiers, no trailing "-"

Ordering (used by release-preflight.sh's version-newer check):

1. the numeric triple is compared numerically;
2. at an equal triple, a version without a suffix is newer than any suffixed
   version;
3. otherwise identifiers are compared left to right: numeric identifiers
   numerically ("-10" > "-2"), alphanumeric identifiers case-insensitively
   ("RC2" > "RC10"); a shorter list that is a prefix of a longer one sorts
   lower. "." and "-" separators are equivalent.

This module is the single implementation of the grammar. The shell wrappers
in release_functions.sh only locate and invoke it.
"""

import re
import sys

_VERSION_RE = re.compile(
    r"([0-9]+)\.([0-9]+)\.([0-9]+)"
    r"(?:-([A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*))?"
)
_SEPARATOR_RE = re.compile(r"[.-]")

_USAGE = """usage: version_compare.py <command> [arguments]

commands:
  validate <version>          exit 0 if valid, 1 otherwise
  compare <left> <right>      print -1, 0 or 1
  newer <candidate> <current> exit 0 if candidate is strictly newer
  highest                     read one version per line from stdin, print the
                              highest
"""


def parse(version):
    """Return ``((major, minor, patch), identifiers_or_None)``.

    Raises ``ValueError`` when the version does not match the grammar.
    """
    if not isinstance(version, str) or not version:
        raise ValueError(f"invalid version: {version!r}")
    match = _VERSION_RE.fullmatch(version)
    if match is None:
        raise ValueError(
            f"invalid version: {version!r} "
            "(expected x.y.z or x.y.z-suffix, without the v prefix)"
        )
    core = tuple(int(part) for part in match.group(1, 2, 3))
    suffix = match.group(4)
    identifiers = tuple(_SEPARATOR_RE.split(suffix)) if suffix is not None else None
    return core, identifiers


def is_well_formed(version):
    """Return True when *version* matches the grammar."""
    try:
        parse(version)
    except ValueError:
        return False
    return True


def _compare_identifiers(left, right):
    for left_identifier, right_identifier in zip(left, right):
        if left_identifier.isdigit() and right_identifier.isdigit():
            left_number = int(left_identifier)
            right_number = int(right_identifier)
            if left_number != right_number:
                return -1 if left_number < right_number else 1
            continue
        left_text = left_identifier.lower()
        right_text = right_identifier.lower()
        if left_text != right_text:
            return -1 if left_text < right_text else 1
    if len(left) != len(right):
        return -1 if len(left) < len(right) else 1
    return 0


def compare(left, right):
    """Compare two versions and return -1, 0 or 1.

    Raises ``ValueError`` when either version does not match the grammar.
    """
    left_core, left_identifiers = parse(left)
    right_core, right_identifiers = parse(right)
    if left_core != right_core:
        return -1 if left_core < right_core else 1
    if left_identifiers is None and right_identifiers is None:
        return 0
    if left_identifiers is None:
        return 1
    if right_identifiers is None:
        return -1
    return _compare_identifiers(left_identifiers, right_identifiers)


def is_newer(candidate, current):
    """Return True when *candidate* is strictly newer than *current*."""
    return compare(candidate, current) > 0


def highest(versions):
    """Return the highest version string from *versions*.

    Raises ``ValueError`` when the iterable is empty or contains an invalid
    version.
    """
    best = None
    for version in versions:
        parse(version)  # validate every candidate, even one that cannot win
        if best is None or compare(version, best) > 0:
            best = version
    if best is None:
        raise ValueError("no versions to compare")
    return best


def _fail(message):
    print(f"version_compare.py: {message}", file=sys.stderr)
    return 2


def _command_validate(arguments):
    if len(arguments) != 1:
        return _fail("validate expects exactly one version")
    return 0 if is_well_formed(arguments[0]) else 1


def _command_compare(arguments):
    if len(arguments) != 2:
        return _fail("compare expects two versions")
    try:
        print(compare(arguments[0], arguments[1]))
    except ValueError as error:
        return _fail(f"compare: {error}")
    return 0


def _command_newer(arguments):
    if len(arguments) != 2:
        return _fail("newer expects two versions")
    try:
        newer = is_newer(arguments[0], arguments[1])
    except ValueError as error:
        return _fail(f"newer: {error}")
    return 0 if newer else 1


def _command_highest(arguments):
    if arguments:
        return _fail("highest takes no arguments; pass versions on stdin")
    versions = [line.strip() for line in sys.stdin if line.strip()]
    if not versions:
        return _fail("highest: no versions on stdin")
    try:
        print(highest(versions))
    except ValueError as error:
        return _fail(f"highest: {error}")
    return 0


def main(argv):
    if not argv:
        print(_USAGE, file=sys.stderr, end="")
        return 2
    command, arguments = argv[0], argv[1:]
    handlers = {
        "validate": _command_validate,
        "compare": _command_compare,
        "newer": _command_newer,
        "highest": _command_highest,
    }
    handler = handlers.get(command)
    if handler is None:
        print(_USAGE, file=sys.stderr, end="")
        return _fail(f"unknown command {command!r}")
    return handler(arguments)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

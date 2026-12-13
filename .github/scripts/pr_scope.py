"""Classify a complete PR diff. Only proven documentation changes skip macOS."""

import re
import subprocess
import sys


DOCS = {b"AGENTS.md", b"CLAUDE.md", b"README.md", b"README.ru.md", b"CONTRIBUTING.md"}
SHA = re.compile(r"[0-9a-fA-F]{40}")


def git(*args):
    return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL)


def scope(args):
    if len(args) != 2 or not all(SHA.fullmatch(arg) for arg in args):
        return "full"
    base, head = args
    try:
        if git("rev-parse", "--is-shallow-repository") != b"false\n":
            return "full"
        # Compare only changes since the fork, even if the base branch moved.
        fork = git("merge-base", "--all", base, head).decode("ascii")
        if not fork.endswith("\n") or not SHA.fullmatch(fork[:-1]):
            return "full"
        paths = git("diff", "--no-renames", "--name-only", "-z", fork[:-1], head, "--")
    except (OSError, subprocess.CalledProcessError, UnicodeDecodeError):
        return "full"

    if paths.endswith(b"\0") and all(path in DOCS for path in paths[:-1].split(b"\0")):
        return "docs"
    return "full"


if __name__ == "__main__":
    print(scope(sys.argv[1:]))

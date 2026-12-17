"""Check the two public instruction files from the repository root."""

import os
from pathlib import Path
import re
import stat
import sys
from urllib.parse import unquote


LIMIT = 32768
ANCHORS = (
    "./build_app.sh", "--install", "`swift test`", "green before a pull request",
    "CI fails on any build warning", "swift test -c release -Xswiftc -enable-testing",
    "tools/check-warnings.sh --release", "`tools/check-warnings.sh` alone",
    "opt-in live probes", "MACDASH_LIVE=1 swift test --filter liveCanary", "No other test does",
    "only synthetic data", "public-hygiene", "Tests never read, move, delete or overwrite",
    "~/Library/Application Support/Moonport", "uses a temporary directory",
    "Code, comments and commit messages are English only", "Every user-facing string is a key",
    "Strings+<Feature>.swift", "an English and a Russian value",
    "`main` is protected", "pull request from its own branch",
    "Apply every rule manually", "Edit `AGENTS.md` directly",
)
FORBIDDEN = re.compile(
    r"@|generated|generator|agent[-_]config|CLAUDE\.md|AGENTS\.override|CLAUDE\.local"
    r"|\.(?:claude|codex|agents)\b|\b(?:global|settings(?:\.local)?)\.json|ORCHESTRATOR\.md"
    r"|\bconfig\.toml|\b(?:shared|project)/global\.md"
    r"|(?<![\w./])-(?:I|L|F|isystem|isysroot|iquote)/"
    r"|\.\./|~/|\$HOME|file:|(?<![\w./:])/|:(?!//)/|[a-z]:\\",
    re.IGNORECASE,
)


def read_instruction(name):
    path = Path(name)
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size < LIMIT:
        raise ValueError
    data = path.read_bytes()
    if b"\r" in data or b"\0" in data or not data.endswith(b"\n"):
        raise ValueError
    return data.decode("utf-8")


def check():
    if any(os.path.lexists(p) for p in ("AGENTS.override.md", "CLAUDE.local.md", ".claude")):
        raise ValueError
    if read_instruction("CLAUDE.md") != "@AGENTS.md\n":
        raise ValueError
    rules = read_instruction("AGENTS.md")
    headings = ("# Moonport", "## Build and test", "## Rules")
    if any(rules.splitlines().count(h) != 1 for h in headings):
        raise ValueError
    if any(anchor not in rules for anchor in ANCHORS):
        raise ValueError

    # Only these complete code spans denote fixture and app paths.
    for path in ("/Users/u", "~/Applications", "~/Library/Application Support/Moonport"):
        rules = rules.replace(f"`{path}`", "")
    if FORBIDDEN.search(unquote(rules)):
        raise ValueError


if __name__ == "__main__":
    try:
        check()
    except (OSError, ValueError):
        sys.exit("Invalid public instructions. Check AGENTS.md, CLAUDE.md and local overrides.")

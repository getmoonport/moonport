"""Offline fixtures for pr_scope.py. All paths are raw git diff -z output."""

import subprocess
import unittest
from unittest.mock import call, patch

import pr_scope


BASE = "a" * 40
HEAD = "B" * 40
FORK = "c" * 40
COMPLETE = b"false\n"
MERGE_BASE = (FORK + "\n").encode()
README = b"README.md\0"


class ScopeTests(unittest.TestCase):
    def classify(self, paths):
        with patch.object(pr_scope, "git", side_effect=[COMPLETE, MERGE_BASE, paths]):
            return pr_scope.scope([BASE, HEAD])

    def test_root_documents(self):
        docs = [b"AGENTS.md", b"CLAUDE.md", b"README.md", b"README.ru.md", b"CONTRIBUTING.md"]
        for path in docs:
            with self.subTest(path=path):
                self.assertEqual(self.classify(path + b"\0"), "docs")
        self.assertEqual(self.classify(b"\0".join(docs) + b"\0"), "docs")

    def test_other_paths_alone_and_mixed(self):
        for path in (
            b"Sources/App.swift", b"Tests/AppTests.swift", b"Package.swift", b"build_app.sh",
            b"tools/check-warnings.sh", b".github/workflows/ci.yml", b".github/scripts/pr_scope.py",
            b"tools/agent-config/agent_config.py", b"tools/agent-config/test_agent_config.py",
            b"tools/agent-config/README.md", b"README.md.swift", b"readme.md", b"docs/README.md",
            b"README.md\nAGENTS.md", b"README.\xff.md",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.classify(path + b"\0"), "full")
                self.assertEqual(self.classify(README + path + b"\0"), "full")

    def test_renames_and_deletions(self):
        # With --no-renames the deleted path remains visible on its own or with the addition.
        code = b"Sources/Old.swift\0"
        for paths in (code, code + README, README + code):
            self.assertEqual(self.classify(paths), "full")
        self.assertEqual(self.classify(README), "docs")

    def test_late_code(self):
        self.assertEqual(self.classify(README * 300 + b"Package.swift\0"), "full")

    def test_empty_or_malformed_diff(self):
        for paths in (b"", b"\0", b"README.md", README + b"AGENTS.md", README + b"\0"):
            with self.subTest(paths=paths):
                self.assertEqual(self.classify(paths), "full")

    def test_invalid_arguments(self):
        with patch.object(pr_scope, "git") as git:
            for args in ([], [BASE], [BASE, HEAD, HEAD], [BASE[:7], HEAD],
                         [BASE, "z" * 40], [BASE, HEAD + "\n"], ["--help", HEAD]):
                self.assertEqual(pr_scope.scope(args), "full")
            git.assert_not_called()

    def test_unreliable_history(self):
        for responses in (
            [b"true\n"], [b""], [COMPLETE, b""], [COMPLETE, MERGE_BASE * 2],
            [COMPLETE, b"\xff\n"], [COMPLETE, b"bad\n"], [FileNotFoundError()],
            [COMPLETE, subprocess.CalledProcessError(1, "git merge-base")],
            [COMPLETE, MERGE_BASE, subprocess.CalledProcessError(1, "git diff", output=README)],
        ):
            with self.subTest(responses=responses), patch.object(pr_scope, "git", side_effect=responses):
                self.assertEqual(pr_scope.scope([BASE, HEAD]), "full")

    def test_diverged_base(self):
        # BASE advanced after FORK. The PR changed only README, unlike BASE..HEAD.
        with patch.object(pr_scope, "git", side_effect=[COMPLETE, MERGE_BASE, README]) as git:
            self.assertEqual(pr_scope.scope([BASE, HEAD]), "docs")
            self.assertEqual(git.call_args_list, [
                call("rev-parse", "--is-shallow-repository"),
                call("merge-base", "--all", BASE, HEAD),
                call("diff", "--no-renames", "--name-only", "-z", FORK, HEAD, "--"),
            ])

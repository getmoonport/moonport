"""Exercise changes during the final archive traversal on fixture trees."""

from contextlib import contextmanager
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("test_night_archive",
                                               Path(__file__).with_name("test_night_archive.py"))
fixtures = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(fixtures)
archive = fixtures.archive


class ArchiveBoundaries(fixtures.ArchiveFixture):
    @contextmanager
    def during_destination_scan(self, mutate):
        original = archive.Tree.assert_unchanged
        observed = False

        def check(tree, fd, kind, step):
            def point(phase):
                nonlocal observed
                step(phase)
                if kind is None and phase == "scan" and not observed:
                    observed = True
                    mutate()

            return original(tree, fd, kind, point)

        with patch.object(archive.Tree, "assert_unchanged", check):
            yield
        self.assertTrue(observed, "final destination traversal did not run")

    def assert_late_pin_blocks_copy(self, queue):
        run_id, source, revision = self.raw_gate()
        job = self.night / queue / "late.job"
        with self.during_destination_scan(lambda: job.write_text(f"dir: {source}\n")):
            failed = self.cli(run_id, revision, copy=True, code=70)
        self.assertIn(f"referenced by {queue}/late.job", failed["reason"])
        self.assertEqual(self.revision(run_id), revision)
        self.assertEqual(self.finals(), [])
        self.assert_released(source)

    def assert_late_pin_blocks_verification(self, queue):
        run_id, source, revision = self.raw_gate()
        copied = self.cli(run_id, revision, copy=True)
        receipt = Path(copied["receipt"])
        original = receipt.read_bytes()
        job = self.night / queue / "late.job"
        with self.during_destination_scan(lambda: job.write_text(f"dir: {source}\n")):
            with self.assertRaisesRegex(fixtures.ERROR, f"referenced by {queue}/late.job"):
                with self.verify(run_id, revision, copied["attempt_id"]):
                    self.fail("late job pin authorized simulation")
        self.assertEqual(self.revision(run_id), revision)
        self.assertEqual(self.finals(), [receipt])
        self.assertEqual(receipt.read_bytes(), original)
        self.assert_released(source)

    def test_late_queue_pin_blocks_copy(self):
        self.assert_late_pin_blocks_copy("queue")

    def test_late_standing_pin_blocks_copy(self):
        self.assert_late_pin_blocks_copy("standing")

    def test_late_queue_pin_blocks_verification(self):
        self.assert_late_pin_blocks_verification("queue")

    def test_late_standing_pin_blocks_verification(self):
        self.assert_late_pin_blocks_verification("standing")

    def test_late_archive_ancestor_move_blocks_copy(self):
        run_id, source, revision = self.raw_gate()
        root = self.mount / "MoonportArchives"
        moved = self.mount / "DisplacedArchives"
        with self.during_destination_scan(lambda: root.rename(moved)):
            failed = self.cli(run_id, revision, copy=True, code=70)
        self.assertIn(root.name, failed["reason"])
        self.assertEqual(self.finals(), [])
        self.assertTrue((moved / "v1" / run_id / failed["attempt_id"]).is_dir())
        self.assert_released(source)

    def test_late_archive_ancestor_move_blocks_verification(self):
        run_id, source, revision = self.raw_gate()
        copied = self.cli(run_id, revision, copy=True)
        receipt = Path(copied["receipt"])
        original = receipt.read_bytes()
        root = self.mount / "MoonportArchives"
        moved = self.mount / "DisplacedArchives"
        with self.during_destination_scan(lambda: root.rename(moved)):
            with self.assertRaisesRegex(fixtures.ERROR, root.name):
                with self.verify(run_id, revision, copied["attempt_id"]):
                    self.fail("displaced archive authorized simulation")
        self.assertEqual(self.finals(), [receipt])
        self.assertEqual(receipt.read_bytes(), original)
        self.assertTrue((moved / "v1" / run_id / copied["attempt_id"]).is_dir())
        self.assert_released(source)

    def test_unchanged_fixture_can_publish_and_yield(self):
        run_id, source, revision = self.raw_gate()
        with self.during_destination_scan(lambda: None):
            copied = self.cli(run_id, revision, copy=True)
        self.assertEqual(copied["status"], "ARCHIVED")
        self.assertEqual(self.finals(), [Path(copied["receipt"])])
        with self.during_destination_scan(lambda: None):
            with self.verify(run_id, revision, copied["attempt_id"]) as (row, rows):
                self.assertEqual(row["revision"], revision)
                self.assertEqual(len(rows), copied["file_count"])
        self.assert_released(source)


if __name__ == "__main__":
    unittest.main()

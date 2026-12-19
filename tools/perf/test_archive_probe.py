"""Exercise deep archive changes during the final volume probe on fixtures."""

from contextlib import contextmanager
import importlib.util
from pathlib import Path
import unittest


SPEC = importlib.util.spec_from_file_location("test_night_archive",
                                               Path(__file__).with_name("test_night_archive.py"))
fixtures = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(fixtures)
archive = fixtures.archive
NESTED_FILE = Path(fixtures.TRACE) / "nested space/data.bin"


class ArchiveProbe(fixtures.ArchiveFixture):
    @contextmanager
    def at_final_probe(self, change):
        start = len(self.read_calls)

        def read(mount):
            info = self.read(mount)
            if len(self.read_calls) == start + 3:
                change()
            return info

        yield read
        self.assertEqual(self.read_calls[start:], [self.mount] * 3)

    def verify_with_reader(self, run_id, revision, attempt, read):
        return archive.verified(self.out, self.night, run_id, revision, self.mount,
                                fixtures.VOLUME_UUID, attempt, read=read, read_disk=self.read_disk,
                                volumes=self.volumes)

    def assert_probe_blocks_copy(self, change):
        run_id, source, revision = self.raw_gate()
        with self.at_final_probe(lambda: change(run_id, source)) as read:
            failed = self.cli(run_id, revision, copy=True, read=read, code=70)
        self.assertIn("payload membership, type or file metadata changed", failed["reason"])
        self.assertEqual(self.finals(), [])
        self.assert_released(source)

    def assert_probe_blocks_verification(self, change):
        run_id, source, revision = self.raw_gate()
        copied = self.cli(run_id, revision, copy=True)
        attempt = copied["attempt_id"]
        payload = self.attempt(run_id, attempt) / "payload"
        receipt = Path(copied["receipt"])
        original = receipt.read_bytes()
        with self.at_final_probe(lambda: change(source, payload)) as read:
            with self.assertRaisesRegex(fixtures.ERROR, "payload membership, type or file metadata changed"):
                with self.verify_with_reader(run_id, revision, attempt, read):
                    self.fail("change during volume probe authorized simulation")
        self.assertEqual(self.finals(), [receipt])
        self.assertEqual(receipt.read_bytes(), original)
        self.assert_released(source)

    def test_source_change_during_probe_blocks_copy(self):
        self.assert_probe_blocks_copy(
            lambda _, source: (source / NESTED_FILE).write_bytes(b"changed during probe"))

    def test_payload_change_during_probe_blocks_copy(self):
        def change(run_id, _):
            payload, = self.mount.glob(f"MoonportArchives/v1/{run_id}/*/payload")
            (payload / NESTED_FILE).write_bytes(b"changed during probe")

        self.assert_probe_blocks_copy(change)

    def test_source_change_during_probe_blocks_verification(self):
        self.assert_probe_blocks_verification(
            lambda source, _: (source / NESTED_FILE).write_bytes(b"changed during probe"))

    def test_payload_change_during_probe_blocks_verification(self):
        self.assert_probe_blocks_verification(
            lambda _, payload: (payload / NESTED_FILE).write_bytes(b"changed during probe"))

    def test_unchanged_fixture_can_publish_and_yield(self):
        run_id, source, revision = self.raw_gate()
        with self.at_final_probe(lambda: None) as read:
            copied = self.cli(run_id, revision, copy=True, read=read)
        self.assertEqual(copied["status"], "ARCHIVED")
        self.assertEqual(self.finals(), [Path(copied["receipt"])])
        with self.at_final_probe(lambda: None) as read:
            with self.verify_with_reader(run_id, revision, copied["attempt_id"], read) as (row, rows):
                self.assertEqual(row["revision"], revision)
                self.assertEqual(len(rows), copied["file_count"])
        self.assert_released(source)


if __name__ == "__main__":
    unittest.main()

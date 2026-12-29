"""Offline checks for the public routing, ownership and publication adapters."""

from contextlib import contextmanager, redirect_stdout
import importlib.util
import io
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
from unittest import TestCase, main, mock
import zlib


spec = importlib.util.spec_from_file_location("snapshot_default", Path(__file__).with_name("snapshot_default.py"))
D = importlib.util.module_from_spec(spec)
spec.loader.exec_module(D)
B = D.B


class Offline(TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(tempfile.gettempdir()).resolve())
        self.root = Path(self.temp.name)
        self.addCleanup(self.temp.cleanup)

    def put(self, name, data):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def test_strict_zip_entry_and_alias(self):
        self.assertEqual(list(B.strict_zip([1, 2], "ab")), [(1, "a"), (2, "b")])
        for left, right in (([1], []), ([], [1]), ([1], [2, 3])):
            with self.assertRaises(ValueError):
                list(B.strict_zip(left, right))
        for key in ("MACDASH_FIXTURE_HOME", "MACDASH_SNAPSHOTS", "SNAPSHOT_EXPORT_ORDERED", "SNAPSHOT_DRAW_PROCESS",
                    "MAC_LOCK_DIR", "ENGINE_REHEARSAL_PLAN"):
            with self.assertRaises(B.Invalid):
                D.check_entry({key: "1"})
        config = {"familyDiagnostic": True, "offline": False, "ordered": {}, "bundle": "/bundle",
                  "selector": "^worker$", "envLines": [
                      "SNAPSHOT-ENV: process=MoonportTests.Check effective AppleLocale=en_US app-domain AppleLocale=unset"]}
        reservation = {"state": None, "home": {"path": "/private/tmp/home"}, "temp": {"path": "/private/tmp/work"}}
        argv, env = B.reserved_argv({}, config, reservation, 42, family=True)
        self.assertEqual(argv[0], "MoonportTests.Check")
        self.assertEqual(argv[1:], B.helper_vector(config["bundle"], config["selector"], True)[1:])
        self.assertEqual(env["SNAPSHOT_DRAW_PROCESS"], argv[0])
        argv, env = B.reserved_argv({}, config, reservation, 42)
        self.assertEqual(argv[0], "swiftpm-testing-helper")
        self.assertNotIn("SNAPSHOT_DRAW_PROCESS", env)
        for invalid in ("MoonportTests.", "MoonportTests.A/B", "name"):
            config["envLines"][0] = config["envLines"][0].replace("MoonportTests.Check", invalid)
            with self.assertRaises(B.Invalid):
                B.ordered_draw_process(config)
            config["envLines"][0] = config["envLines"][0].replace(invalid, "MoonportTests.Check")

    def test_routes(self):
        rows = {}
        for theme in ("dark", "light"):
            rows[theme] = [
                {"state": f"content-case-{index}-{theme}", "family": family,
                 "storageSeed": str(index) if family in ("storageEnglish", "storageRussian") else None,
                 "phoneRoles": [] if family == "iphone" else None, "imports": False, "raw": False}
                for index, family in enumerate(family for family, count in B.FAMILY_COUNTS for _ in range(count))]
        catalog = B.frame({"version": 1, "limit": 3, **rows})[:-1]
        catalog_sha = B.sha(catalog)
        groups = {key: [] for key in D.SCHEDULES}
        for theme, states in rows.items():
            states = [item["state"] for item in states]
            groups["combined"].extend({"theme": theme, "states": states[i:i + 3]} for i in range(0, 450, 3))
            groups["pairA"].extend({"theme": theme, "states": states[i:i + 2]} for i in range(450, 462, 2))
            groups["combined"].extend({"theme": theme, "states": [state]} for state in states[462:])
        schedules = {}
        for key, value in groups.items():
            data = B.frame({"version": 1, "catalogSHA": catalog_sha, "groups": value})
            schedules[key] = {"file": key + ".json", "sha256": B.sha(data)}
            self.put(key + ".json", data)
        launches = [{"name": "first", "schedule": "combined", "first": 1, "count": 1},
                    {"name": "pair", "schedule": "pairA", "first": 1, "count": 12}]
        launches.extend({"name": f"range-{i}", "schedule": "combined", "first": 2 + i * 12,
                         "count": min(12, 395 - i * 12)} for i in range(32))
        launches[-1]["count"] = 23
        self.assertEqual(len(launches), 34)
        self.assertTrue(all(sum(len(g["states"]) for g in groups[x["schedule"]][x["first"] - 1:x["first"] - 1 + x["count"]])
                            <= 45 for x in launches))
        mapping = {"version": 1, "catalogSHA": catalog_sha, "schedules": schedules, "launches": launches}
        map_path = self.put("hybrid-primary.json", B.frame(mapping))
        with mock.patch.multiple(D, CATALOG_SHA=catalog_sha, MAP_SHA=B.sha(map_path.read_bytes()), SCHEDULES=schedules):
            full, names = D.named_plan(self.root, catalog, [])
            self.assertEqual([(p["first"], p["count"], p["groups"]) for p in full],
                             [(l["first"], l["count"], groups[l["schedule"]][l["first"] - 1:l["first"] - 1 + l["count"]])
                              for l in launches])
            self.assertEqual(D.named_plan(self.root, catalog, ["*"]), (full, names))
            partial, selected = D.named_plan(self.root, catalog, [
                "content-case-0-dark", "content-case-2-dar?", "content-case-2-dark", "content-case-450-dark",
                "content-case-509-light"])
            self.assertEqual(selected, ["content-case-0-dark", "content-case-2-dark",
                                       "content-case-450-dark", "content-case-509-light"])
            self.assertEqual([[g["states"] for g in p["groups"]] for p in partial],
                             [[[selected[0]], [selected[1]]], [[selected[2]]], [[selected[3]]]])
            self.assertTrue(all(p["first"] == 1 and p["count"] == len(p["groups"]) for p in partial))
            with self.assertRaises(D.Usage):
                D.named_plan(self.root, catalog, ["-leading-dash"])
            with self.assertRaises(B.Invalid):
                D.named_plan(self.root, catalog + b" ", [])
            launches[0]["first"] = 2
            map_path.write_bytes(B.frame(mapping))
            with self.assertRaises(B.Invalid):
                D.named_plan(self.root, catalog, [])
            with mock.patch.object(D, "MAP_SHA", B.sha(map_path.read_bytes())):
                with self.assertRaises(B.Invalid):
                    D.named_plan(self.root, catalog, [])
            launches[0]["first"] = 1
            path = self.root / schedules["combined"]["file"]
            path.write_bytes(path.read_bytes() + b" ")
            map_path.write_bytes(B.frame(mapping))
            with self.assertRaises(B.Invalid):
                D.named_plan(self.root, catalog, [])

    def test_inventory_pin(self):
        item = self.put("member", b"unchanged")
        pinned = self.put("inventory", B.sha(item.read_bytes()).encode() + b"\tmember\n")
        self.assertEqual(D.E.read_inventory({"member"}, pinned, self.root), pinned.read_bytes())
        item.write_bytes(b"changed")
        with self.assertRaises(B.Invalid):
            D.E.read_inventory({"member"}, pinned, self.root)
        with tempfile.TemporaryDirectory(prefix="moonport-snapshot-test-", dir="/private/tmp") as directory:
            home = B.private_dir(Path(directory) / "home")
            pin = B.directory_fact(home, private=True)
            config = {"cwd": str(D.ROOT), "pins": {}, "offline": True, "sharedHome": pin,
                      "environment": {"HOME": str(home)}, "comparisonEnvironment": {"HOME": str(home)}}
            with D.E.shared_home(config, initially_empty=True):
                pass
            (home / "reused").write_bytes(b"residue")
            with self.assertRaises(B.Invalid):
                with D.E.shared_home(config, initially_empty=True):
                    self.fail("reused home was admitted")

    def test_lock_record_and_ancestor(self):
        root = self.root / "lock"
        root.mkdir(mode=0o700)
        owner = "run-" + "1" * 32
        record = {"owner": owner, "pid": 101, "purpose": D.LOCK.PURPOSE, "start": "start", "since": "since"}
        python = "/Applications/Fixture Xcode.app/Contents/Developer/usr/bin/python3"
        argv = [python, "-IB", "/fixtures/lock tool/mac_lock.py", "run", "--purpose", D.LOCK.PURPOSE, "--", "/bin/true"]
        rows = {101: {"pid": 101, "uid": os.getuid(), "parent": 2, "start": "start",
                      "command": " ".join(argv), "executable": python, "argv": argv},
                102: {"pid": 102, "uid": os.getuid(), "parent": 101, "start": "child", "command": "snapshot"}}

        def observe(pid, *, arguments=False):
            if arguments:
                self.assertEqual(pid, 101)
            return dict(rows[pid])
        path = self.put("lock/lock.json", B.frame(record))
        self.put("lock/guard", b"")
        fact = D.LOCK.verify_outer(root, owner, 102, observe=observe)
        self.assertEqual(fact, {"record": record, "holder": rows[101]})
        lookalike = [python, "-IB", "wrapper.py", "/tmp/mac_lock.py", "run", "--purpose", D.LOCK.PURPOSE, "--", "sentinel"]
        with mock.patch.dict(rows[101], {"argv": lookalike, "command": " ".join(lookalike)}):
            with self.assertRaisesRegex(ValueError, "unverified external lock holder"):
                D.LOCK.verify_outer(root, owner, 102, observe=observe)
        with D.LOCK.guarded_directory(root):
            with self.assertRaises(BlockingIOError):
                D.LOCK.verify_outer(root, owner, 102, observe=observe)
        for field, changed in (("start", "new"), ("command", "fake"), ("uid", os.getuid() + 1)):
            with mock.patch.dict(rows[101], {field: changed}):
                with self.assertRaises(ValueError):
                    D.LOCK.verify_outer(root, owner, 102, expected=fact, observe=observe)
        with mock.patch.dict(rows[102], {"parent": 1}):
            with self.assertRaises(ValueError):
                D.LOCK.verify_outer(root, owner, 102, expected=fact, observe=observe)
        with self.assertRaises(ValueError):
            D.LOCK.verify_outer(root, "copied", 102, observe=observe)
        with self.assertRaises(ValueError):
            with D.LOCK.standalone(root, D.LOCK.PURPOSE, observe=observe, probe=lambda *_: None):
                self.fail("live record replaced")
        def unverified(_):
            raise ValueError("missing process evidence")
        with self.assertRaises(ValueError):
            with D.LOCK.standalone(root, D.LOCK.PURPOSE, observe=unverified, probe=lambda *_: None):
                self.fail("unverifiable record replaced")
        self.assertEqual(path.read_bytes(), B.frame(record))
        link = self.root / "other"
        link.symlink_to(root)
        with self.assertRaises(ValueError):
            D.LOCK.verify_outer(link, owner, 102, observe=observe)
        guard = root / "guard"
        guard.unlink()
        guard.symlink_to(path)
        with self.assertRaises(OSError):
            D.LOCK.verify_outer(root, owner, 102, observe=observe)

    def test_guard(self):
        surface = "scale=2.0 awake=true console=true logged_in=true locked=false permission=true\n"
        before = "2000-01-01 UTC +0000\n"
        after = "2000-01-02 UTC +0000\n"
        for source in D.GUARD.SOURCES:
            D.GUARD.check_observations(surface, after, before, source + "\n")
            for mode in (0, 1):
                self.assertTrue(D.E.has_positive_power(f"power_source={source} lowpowermode=['{mode}']".encode()))
        for old, new in (("2.0", "1.0"), ("locked=false", "locked=true"), ("permission=true", "permission=false")):
            with self.assertRaises(ValueError):
                D.GUARD.check_observations(surface.replace(old, new), after, before, D.GUARD.SOURCES[0])
        rows = D.GUARD.assertion_rows("pid 10(caffeinate) PreventUserIdleDisplaySleep\npid 11(other) UserIsActive", 10)
        D.GUARD.require_assertions(rows)
        with self.assertRaises(ValueError):
            D.GUARD.require_assertions([], full=False)

    def test_meter_exact_cap_failure_timeout_and_cancellation(self):
        budget = D.METER._MEMORY_BUDGET
        observations = {os.getpid(): (1, budget - 2), 111: (2, 1), 112: (3, 1)}
        inspect = mock.Mock()
        inspect.tree.return_value = observations
        times = [1]
        meter = D.METER.Meter(inspect=inspect, clock=lambda: times[0])
        with meter.job("cap", self.root / "cap.json", 300) as evidence:
            self.assertEqual(evidence["max_bytes"], budget)
            self.assertEqual(evidence["identities"], {"111": 2, "112": 3})
        observations[112] = 3, 2
        with self.assertRaises(D.METER.Stopped):
            with meter.job("cap+1", self.root / "over.json", 300):
                self.fail("over budget admitted")
        meter = D.METER.Meter(inspect=inspect, clock=lambda: times[0])
        inspect.tree.side_effect = OSError("sample unavailable")
        with self.assertRaises(D.METER.Stopped):
            with meter.job("samples", self.root / "samples.json", 300):
                meter.sample()
                meter.sample()
                meter.checkpoint()
        inspect.tree.side_effect = None
        observations[112] = 3, 1
        meter = D.METER.Meter(inspect=inspect, clock=lambda: times[0])
        with self.assertRaises(D.METER.Stopped):
            with meter.job("timeout", self.root / "timeout.json", 300):
                times[0] += 300
        meter = D.METER.Meter(inspect=inspect, clock=lambda: times[0])
        with self.assertRaises(B.Cancelled):
            with meter.job("cancel", self.root / "cancel.json", 300) as evidence:
                evidence["exit"] = 0
                raise B.Cancelled("stopped while processing")
        self.assertIn(b"stopped while processing", (self.root / "cancel.json").read_bytes())
        meter.owned[113] = 4
        inspect.tree.return_value = {os.getpid(): (1, 1)}

        def reused_identity(pid):
            if pid == 113:
                return 5, 1
            raise ProcessLookupError()

        inspect.identity.side_effect = reused_identity
        with mock.patch.object(os, "kill") as kill:
            self.assertEqual(meter.teardown(lambda: None), {"signals": [], "survivors": {}})
            kill.assert_not_called()

    def test_receipt_membership_and_stops(self):
        base = self.root
        authority = B.private_dir(base / "authority")
        recovery = B.private_dir(base / "recovery")
        outer = B.private_dir(base / "engine")
        group = B.private_dir(outer / "group-1")
        report_dir = B.private_dir(group / "report")
        descriptor = {"base": B.directory_fact(base, private=True), "session": "fixture", "scheduleID": "schedule"}
        descriptor_path = base / "descriptor.json"
        B.write(descriptor_path, B.frame(descriptor))
        claim = {"base": descriptor["base"], "authority": B.directory_fact(authority, private=True),
                 "descriptor": B.digest_fact(descriptor_path), "config": {"ordered": {"first": 1, "count": 1}}}
        B.write(recovery / "header.json", B.frame({"version": 1}))
        header = B.digest_fact(recovery / "header.json")
        admission = {"recoveryDirectory": B.directory_fact(recovery, private=True), "recoveryHeader": header}
        freeze = {"index": 1, "originalFreeze": {"path": "fixture"}}
        entry = {"key": ["schedule", 1, 1], "state": "state", "theme": "dark", "occurrence": "fixture",
                 "prefix": [], "output": "fixture", "originals": [], "captures": [1, 2], "reference": {}}
        observed = dict(entry, d2={"verified": True})
        report = {"status": 0, "missing": [], "unstarted": [], "errors": [], "cleanupLog": [],
                  "prefix": ["fixture"], "started": None, "actual": [observed],
                  "terminal": {"result": "complete", "first": None, "secondary": []},
                  "wrapper": {"wrapperExit": 0, "error": None, "collector": {"helperExit": 0}}}
        report_path = report_dir / "report.json"
        B.write(report_path, B.frame(report))
        seal_path = report_dir / "raw-seal.json"
        B.write(seal_path, B.frame({"files": [], "directories": []}))
        closure = {"index": 1, "status": 0, "observed": 1, "report": B.digest_fact(report_path),
                   "seal": B.digest_fact(seal_path)}
        pins = []
        for i, (kind, value) in enumerate((("claim", claim), ("admission", admission), ("freeze", freeze), ("closure", closure))):
            path = authority / f"{i}.json"
            B.write(path, B.frame({"version": 1, "session": "fixture", "kind": kind, "value": value,
                                  "previousSHA": pins[-1]["sha256"] if pins else None}))
            pins.append(B.digest_fact(path))
        permit_path = recovery / "permit-1.json"
        B.write(permit_path, B.frame({"originalFreeze": freeze["originalFreeze"], "index": 1,
                                    "headerSHA": header["sha256"], "previousCommitSHA": None, "positions": [entry]}))
        permit = B.digest_fact(permit_path)
        commit_path = recovery / "commit-1.json"
        B.write(commit_path, B.frame({"index": 1, "headerSHA": header["sha256"], "permitSHA": permit["sha256"],
                                     "closure": closure, "entries": [entry]}))
        receipt = {"descriptor": descriptor, "authority": pins, "tip": pins[-1], "first": 1, "end": 2,
                   "records": [[permit, B.digest_fact(commit_path)]]}
        with mock.patch.object(B, "ordered_inputs", return_value=([{"states": ["state"]}], None, None)):
            self.assertEqual(D.ORDER.verify_receipt(D.E, receipt), [([entry], closure)])
            stage = recovery / "stage-1.json"
            commit_path.rename(stage)
            with self.assertRaises(B.Invalid):
                D.ORDER.verify_receipt(D.E, receipt)
            stage.rename(commit_path)
            stop = authority / "stop.json"
            B.write(stop, b"stop")
            with self.assertRaises(B.Invalid):
                D.ORDER.verify_receipt(D.E, receipt)
            stop.unlink()
            seal_path.write_bytes(b"changed")
            with self.assertRaises(B.Invalid):
                D.ORDER.verify_receipt(D.E, receipt)
            seal_path.write_bytes(B.frame({"files": [], "directories": []}))
            for changed in ({key: value for key, value in observed.items() if key != "d2"},
                            dict(observed, prefix=["unrelated"]), dict(observed, occurrence="different")):
                with self.subTest(changed=changed):
                    edited = dict(report, actual=[changed])
                    report_path.write_bytes(B.frame(edited))
                    changed_closure = dict(closure, report=B.digest_fact(report_path))
                    commit_path.write_bytes(B.frame({"index": 1, "headerSHA": header["sha256"],
                                                    "permitSHA": permit["sha256"], "closure": changed_closure,
                                                    "entries": [entry]}))
                    last = authority / "3.json"
                    last.write_bytes(B.frame({"version": 1, "session": "fixture", "kind": "closure",
                                              "value": changed_closure, "previousSHA": pins[2]["sha256"]}))
                    changed_tip = B.digest_fact(last)
                    with self.assertRaises(B.Invalid):
                        D.ORDER.verify_receipt(D.E, dict(receipt, tip=changed_tip, authority=pins[:3] + [changed_tip],
                                                       records=[[permit, B.digest_fact(commit_path)]]))

    def test_public_rows_masks_orphans_and_mutation(self):
        names = ["same", "size", "changed", "missing"]
        verdicts = ["same", "SIZE-CHANGED", "CHANGED", "NO-REF"]
        parts = ["0.0000", "100.0000", "3.1250", "-"]
        reference_names = names[:3] + ["old-ref", "other-ref"]
        for name in reference_names:
            self.put(f"Tests/Snapshots/{name}.png", b"reference")
        self.put("Tests/Snapshots/manifest.txt", b"# state\nold-manifest\tentry\nother-manifest\tentry\n")
        group = self.root / "group"
        entries, sealed = [], []
        native = b"\t".join(name.encode() for name in B.COLUMNS) + b"\n"
        journal = []

        def put(path, value, role=None):
            item = self.put(str(path.relative_to(self.root)), value)
            pin = B.digest_fact(item, empty=True)
            sealed.append(pin)
            return dict(pin, role=role, path=str(item.relative_to(group / "root"))) if role else None

        for state, verdict, part in B.strict_zip(names, verdicts, parts):
            output = group / "root" / state
            row = f"{state}\tn/a\t0\t-\t-\t{part}\t0 px\t{verdict}\t-\n".encode()
            files = [put(output / "current" / (state + ".png"), state.encode(), "png"),
                     put(output / "rendered.tsv", (state + "\tok\n" + B.footer(state)).encode(), "rendered.tsv"),
                     put(output / "timing.txt", b"render_seconds: 0.5\n", "timing.txt"),
                     put(output / "results.tsv", native + row + B.footer(state).encode(), "results.tsv"),
                     put(output / "compare.log", b"", "compare.log")]
            (output / "diff").mkdir()
            if verdict == "CHANGED":
                files.append(put(output / "diff" / (state + ".png"), b"mask", "mask"))
            entries.append({"state": state, "occurrence": state, "output": str(output), "originals": files,
                            "reference": B.comparison_reference(row, verdict)})
            for kind, data in (("spawn", {"pid": 1, "role": "comparator"}), ("exit", {"pid": 1, "role": "comparator",
                               "status": B.status(0)}), ("comparison-interval", {"pid": 1, "startNS": 1, "endNS": 2})):
                journal.append(B.frame({"kind": kind, "occurrence": state, "data": data}))
        put(group / "root/swift-test.log", b"worker once\n")
        put(group / "observation/journal.jsonl", b"".join(journal))
        seal = self.put("group/report/raw-seal.json", B.frame({"files": sealed}))
        closure = {"report": {"path": str(group / "report/report.json")}, "seal": {"path": str(seal)}}
        patterns = ["same", "size", "changed", "missing", "old-*", "size"]
        refs = [f"Tests/Snapshots/{name}.png" for name in reference_names]
        matches = D.prefs_match(patterns)
        for case in ("ok", "missing", "extra", "mutated", "mask", "journal-drift", "failed"):
            with self.subTest(case=case):
                out = B.private_dir(self.root / case)
                results = D.RESULTS.Results(D.E, out, names, patterns, matches, refs)
                results.refs = self.root / "Tests/Snapshots"
                supplied = entries
                altered = None
                if case == "missing":
                    supplied = entries[:-1]
                if case == "extra":
                    supplied = entries + [entries[-1]]
                if case == "mutated":
                    altered = group / "root/same/current/same.png"
                    altered.write_bytes(b"changed")
                if case == "mask":
                    self.put("group/root/same/diff/extra.png", b"extra")
                if case in ("journal-drift", "failed"):
                    altered = group / "observation/journal.jsonl"
                    original_journal = altered.read_bytes()
                    altered.write_bytes(original_journal.replace(b'"status":"0"', b'"status":"1"'))
                    if case == "failed":
                        changed = B.digest_fact(altered)
                        seal.write_bytes(B.frame({"files": [changed if pin["path"] == str(altered) else pin
                                                           for pin in sealed]}))
                if case == "ok":
                    self.assertEqual(results.collect([(entries, closure)], lambda: None), names)
                    self.assertEqual((results.stage / "manifest-orphans.txt").read_bytes(), b"old-manifest\n")
                    self.assertEqual(list((results.stage / "diff").iterdir()), [results.stage / "diff/changed.png"])
                    expected = native + b"".join(("\t".join(e["reference"]["row"]) + "\n").encode() for e in entries)
                    expected += b"old-ref\tn/a\t0\t-\t-\t-\t0 px\tORPHAN-REF\t-\n"
                    expected += ("".join(f"# only: {p}\n" for p in patterns) + "# complete 4 states (filtered)\n").encode()
                    self.assertEqual((results.stage / "results.tsv").read_bytes(), expected)
                    results.verify(lambda: None)
                    inspect = mock.Mock()
                    inspect.tree.return_value = {os.getpid(): (1, D.METER._MEMORY_BUDGET)}
                    with D.METER.Meter(inspect=inspect) as meter:
                        results.publish(D.E.local("snapshot_engine_coordinator"), meter.checkpoint,
                                        lambda commit: meter.job("publication", self.root / "publication.json",
                                                                 300, commit=commit))
                    with redirect_stdout(io.StringIO()):
                        self.assertEqual(results.summary(), 2)
                    self.assertEqual((out / "results.tsv").read_bytes(), expected)
                else:
                    if case == "failed":
                        expect = self.assertRaisesRegex(B.Invalid, "failed sealed comparator")
                    elif case == "journal-drift":
                        expect = self.assertRaisesRegex(B.Invalid, "unsealed or changed snapshot evidence")
                    else:
                        expect = self.assertRaises((B.Invalid, KeyError))
                    with expect:
                        results.collect([(supplied, closure)], lambda: None)
                    self.assertFalse((out / "results.tsv").exists())
                if case == "mutated":
                    altered.write_bytes(b"same")
                if case in ("journal-drift", "failed"):
                    altered.write_bytes(original_journal)
                    seal.write_bytes(B.frame({"files": sealed}))
                if case == "mask":
                    (group / "root/same/diff/extra.png").unlink()

    def test_stopped_publication_cannot_commit_results(self):
        out = B.private_dir(self.root / "out")
        B.private_dir(out / ".bin")
        results = D.RESULTS.Results(D.E, out, ["state"], [], D.prefs_match([]), [])
        results.write("results.tsv", b"fixture\n# complete 1 states\n")
        inspect = mock.Mock()
        inspect.tree.return_value = {os.getpid(): (1, D.METER._MEMORY_BUDGET)}
        supervisor = object.__new__(D.Supervisor)
        supervisor.out, supervisor.base = out, self.root
        supervisor.sequence, supervisor.keep, supervisor.children = 0, None, []
        supervisor.meter = D.METER.Meter(inspect=inspect)
        supervisor.plan = mock.Mock(return_value=([], ["state"]))
        supervisor.capture = mock.Mock(return_value=[])
        supervisor.assemble = mock.Mock(return_value=results)
        results.summary = mock.Mock(return_value=0)
        digest = B.digest_fact

        def check_digest(path, *args, **kwargs):
            if Path(path).name == ".verified-results.tsv":
                inspect.tree.return_value = {os.getpid(): (1, D.METER._MEMORY_BUDGET + 1)}
            return digest(path, *args, **kwargs)

        try:
            with mock.patch.object(B, "digest_fact", side_effect=check_digest):
                with self.assertRaisesRegex(D.METER.Stopped, "exceeds"):
                    supervisor.run()
        finally:
            self.assertFalse((out / "results.tsv").exists())
        results.summary.assert_not_called()

    def test_sheet_strips_and_failed_producer(self):
        height = D.RESULTS.strip_height
        self.assertEqual(sum(height(i, min(16, 440 - i), 440) for i in range(0, 440, 16)), 176950)
        self.assertLess(height(0, 16, 440) * D.RESULTS.WIDTH * 4, 43_000_000)
        rows = 17

        @contextmanager
        def job(_):
            yield

        @contextmanager
        def producer(start, count):
            data = bytes([start]) * (height(start, count, rows) * D.RESULTS.WIDTH * 4)
            yield io.BytesIO(data)

        path = self.root / "sheet.png"
        D.RESULTS.stream_sheet(B, path, rows, producer, job, lambda: None)
        raw = path.read_bytes()
        self.assertEqual(struct.unpack(">II", raw[16:24]), (1640, 6904))
        offset, compressed = 8, bytearray()
        while offset < len(raw):
            length, kind = struct.unpack(">I4s", raw[offset:offset + 8])
            if kind == b"IDAT":
                compressed.extend(raw[offset + 8:offset + 8 + length])
            offset += length + 12
        data = zlib.decompress(compressed)
        stride = D.RESULTS.WIDTH * 4 + 1
        boundary = height(0, 16, rows) * stride
        self.assertEqual(data[boundary - 1:boundary + 2], b"\x00\x00\x10")

        @contextmanager
        def short(_, __):
            yield io.BytesIO(b"")

        @contextmanager
        def failed(_, __):
            raise subprocess.CalledProcessError(3, "sheet")
            yield

        with self.assertRaises(B.Invalid):
            D.RESULTS.stream_sheet(B, self.root / "short", 1, short, job, lambda: None)
        with self.assertRaises(subprocess.CalledProcessError):
            D.RESULTS.stream_sheet(B, self.root / "failed", 1, failed, job, lambda: None)

    def test_disposable_bless_branch(self):
        target = self.root / "product/tools/visual/snapshots.sh"
        target.parent.mkdir(parents=True)
        shutil.copy2(D.HERE / "snapshots.sh", target)
        base = "product/Tests/Snapshots/"
        refs = ("old-dark", "untouched-light", "same-dark")
        for state in refs:
            self.put(base + state + ".png", state.encode())
        original_manifest = b"# manifest\nold-dark\told\nuntouched-light\toriginal\nsame-dark\toriginal\n"
        manifest = self.put(base + "manifest.txt", original_manifest)
        run = self.root / "run"
        info = self.put("run/build-info.txt", b"git_commit: fixture-dirty\nmacos: fixture\nxcodebuild_version: fixture\n")
        for state in ("fresh-dark", "same-dark"):
            self.put("run/current/" + state + ".png", b"new")
        rows = b"header\n" + b"".join(
            f"{name}\tn/a\t0\t-\t-\t-\t0 px\t{verdict}\t-\n".encode() for name, verdict in
            (("fresh-dark", "NO-REF"), ("old-dark", "ORPHAN-REF"), ("same-dark", "same"),
             ("bad-dark", "RENDER-FAILED"), ("untouched-light", "ORPHAN-REF")))
        result = self.put("run/results.tsv", rows)

        def bless(*states):
            return subprocess.run(["/bin/bash", target, "--bless", run, *states], capture_output=True,
                                  env=dict(os.environ, TMPDIR=str(self.root))).returncode

        self.assertEqual(bless("fresh-dark", "--allow-dirty"), 1)
        result.write_bytes(rows + b"# only: *-dark\n# complete 3 states (filtered)\n")
        self.assertEqual(bless("fresh-dark"), 1)
        self.assertEqual(bless("unknown", "--allow-dirty"), 1)
        self.assertEqual(bless("bad-dark", "--allow-dirty"), 1)
        self.assertEqual(bless("untouched-light", "--allow-dirty"), 1)
        info.write_bytes(b"macos: fixture\n")
        self.assertEqual(bless("fresh-dark"), 1)
        self.assertEqual(manifest.read_bytes(), original_manifest)
        info.write_bytes(b"git_commit: fixture-dirty\nmacos: fixture\nxcodebuild_version: fixture\n")
        self.assertEqual(bless("fresh-dark", "--allow-dirty"), 0)
        self.assertEqual((self.root / base / "fresh-dark.png").read_bytes(), b"new")
        info.write_bytes(b"git_commit: fixture\nmacos: fixture\nxcodebuild_version: fixture\n")
        result.write_bytes(result.read_bytes().replace(b"untouched-light\tn/a\t0\t-\t-\t-\t0 px\tORPHAN-REF\t-\n", b""))
        self.assertEqual(bless(), 0)
        self.assertFalse((self.root / base / "old-dark.png").exists())
        self.assertEqual((self.root / base / "untouched-light.png").read_bytes(), b"untouched-light")
        self.assertEqual((self.root / base / "same-dark.png").read_bytes(), b"same-dark")
        self.assertIn(b"untouched-light\toriginal\nsame-dark\toriginal\n", manifest.read_bytes())


if __name__ == "__main__":
    main()

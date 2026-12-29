"""Supervisor for the full and filtered offscreen snapshot command."""

from collections import Counter
from contextlib import contextmanager
from datetime import datetime
import importlib.util
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid


HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
MAP_SHA = "5a04137baab51a44ed2161a832b49baa1ca260444f059d24f688df08ad9f148d"
CATALOG_SHA = "472a44ffc4bd7394baa98a48de695ac7276b945748c514b4f309605e99223eaa"
SCHEDULES = {
    "combined": {"file": "hybrid-trios-and-singles.json",
                 "sha256": "bbd9f3c86540fdee8645ff118b1241dafcc504115f077a933845e7996ce5f39c"},
    "pairA": {"file": "soc-chart-first.json",
              "sha256": "bce47d4c2d1daed0926939dc985bc48fc11f939976ffbc6d58832526d36aea5c"},
}
CHECK_SOURCES = ("SnapshotBatteryWorkerCheck.swift", "SnapshotBatteryWorkerCheckSelfTest.swift",
                 "SnapshotBatteryWorkerCheckRegression.swift")
CODE_FILES = (
    "snapshots.sh", "snapshot_default.py", "snapshot_results.py", "snapshot_engine.py",
    "snapshot_engine_bench.py", "snapshot_engine_reconcile.py", "snapshot_engine_coordinator.py", "snapshot_engine_rehearsal.py",
    "snapshot_order_runner.py", "snapshot_order_recovery.py", "meter.py", "mac_lock.py", "locked.py",
    "watchdog.py", "power.py", "OffscreenPreflight.swift", *CHECK_SOURCES, "hybrid-primary.json",
    *(item["file"] for item in SCHEDULES.values()),
)
GUARD_FILES = ("mac_lock.py", "locked.py", "watchdog.py", "power.py")
SUPPORT = ("Moonport", "MacDashboard")
JOB_LIMIT = 300
RANGE_LIMIT = 317


def local(name):
    spec = importlib.util.spec_from_file_location(name, HERE / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


E = local("snapshot_engine")
B = E.B
LOCK = local("mac_lock")
GUARD = local("locked")
METER = local("meter")
ORDER = local("snapshot_order_runner")
RESULTS = local("snapshot_results")


class Usage(ValueError):
    pass


class Scale(ValueError):
    pass


def check_entry(environment):
    B.need(not any(key != "MAC_LOCK_OWNER" and key.startswith(
        ("MACDASH_", "MAC_LOCK_", "ENGINE_REHEARSAL_", "SNAPSHOT_")) for key in environment),
        "inherited snapshot, fixture, rehearsal, worker, lock or alias control")


def fenced_home(path):
    B.private_dir(path)
    B.need(not any(os.path.lexists(path / "Library/Application Support" / name) for name in SUPPORT),
           "support directory in disposable home")
    return path


def prefs_match(patterns):
    for pattern in patterns:
        if not pattern or any(character in pattern for character in "\t\n[]\\"):
            raise Usage(f"invalid --only pattern: {pattern!r}")
    expressions = [re.compile(re.escape(pattern).replace(r"\*", ".*").replace(r"\?", "."), re.S)
                   for pattern in patterns]
    return lambda name: not expressions or any(pattern.fullmatch(name) for pattern in expressions)


def named_plan(visual, export, patterns):
    matches = prefs_match(patterns)
    B.need(B.sha(export) == CATALOG_SHA, "ordered catalog digest differs")
    catalog, indexed = B.ordered_catalog(export)
    mapping_path = visual / "hybrid-primary.json"
    map_bytes = B.read(mapping_path)
    B.need(B.sha(map_bytes) == MAP_SHA, "hybrid launch map digest differs")
    mapping = LOCK.json_object(map_bytes)
    B.fields(mapping, "version catalogSHA schedules launches")
    B.need(mapping["version"] == 1 and mapping["catalogSHA"] == CATALOG_SHA and mapping["schedules"] == SCHEDULES,
           "wrong hybrid map identity")
    schedules, indices = {}, set()
    for key, schedule in SCHEDULES.items():
        raw = B.read(visual / schedule["file"])
        B.need(B.sha(raw) == schedule["sha256"], "hybrid schedule digest differs: " + key)
        groups, version = B.ordered_schedule_version(raw, catalog, indexed, CATALOG_SHA)
        B.need(version == 1, "hybrid schedule is not v1")
        schedules[key] = groups
        indices.update((key, i) for i in range(1, len(groups) + 1))
    names, seen_groups, seen_states, sizes, plans = set(), set(), set(), Counter(), []
    B.need(len(mapping["launches"]) == 34, "wrong hybrid launch count")
    for launch in mapping["launches"]:
        B.fields(launch, "name schedule first count")
        name, key, first, count = (launch[k] for k in ("name", "schedule", "first", "count"))
        B.need(re.fullmatch(r"[A-Za-z0-9-]+", name) and name not in names and key in schedules
               and type(first) is int and type(count) is int and first >= 1 and count >= 1
               and first + count - 1 <= len(schedules[key]), "wrong hybrid launch boundary")
        names.add(name)
        source = schedules[key][first - 1:first - 1 + count]
        B.need(1 <= sum(len(group["states"]) for group in source) <= 45, "hybrid range outside frame bound")
        kept, lineage = [], []
        for index, group in enumerate(source, first):
            states = group["states"]
            B.need((key, index) not in seen_groups and len(set(states)) == len(states)
                   and not seen_states.intersection(states), "hybrid source group or state repeated")
            seen_groups.add((key, index))
            seen_states.update(states)
            sizes[len(states)] += 1
            selected = [(ordinal, state) for ordinal, state in enumerate(states, 1) if matches(state)]
            if len(selected) == len(states):
                kept.append(group)
            else:
                kept.extend({"theme": group["theme"], "states": [state]} for _, state in selected)
            lineage.extend({"sourceIndex": index, "sourceOrdinal": ordinal, "state": state}
                           for ordinal, state in selected)
        if not kept:
            continue
        definition = SCHEDULES[key]
        projection = None if kept == source else B.frame({"version": 1, "catalogSHA": CATALOG_SHA, "groups": kept})
        schedule_sha = B.sha(projection) if projection is not None else definition["sha256"]
        identity = {"mapSHA": MAP_SHA, "name": name, "sourceScheduleSHA": definition["sha256"],
                    "scheduleSHA": schedule_sha, "sourceFirst": first, "sourceCount": count, "items": lineage}
        plans.append({"identity": identity, "scheduleID": B.sha(B.frame(identity)), "groups": kept,
                      "schedule": visual / definition["file"], "projection": projection,
                      "first": 1 if projection is not None else first, "count": len(kept)})
    B.need(seen_groups == indices and seen_states == {name.decode() for name in indexed}
           and sizes == {3: 300, 2: 12, 1: 96}, "hybrid range coverage or group sizes differ")
    ordered = [row["state"] for theme in ("dark", "light") for row in catalog[theme] if matches(row["state"])]
    if not ordered:
        raise Usage("ERROR: --only matched no state of the suite: " + " ".join(patterns))
    return plans, ordered


def source_facts():
    sources, references = E.memberships(ROOT)
    return {kind: {name: B.digest_fact(ROOT / name, empty=True) for name in sorted(members, key=str.encode)}
            for kind, members in (("source", sources), ("references", references))}


def before_build(out):
    check_entry(os.environ)
    B.need(sys.version_info >= (3, 9) and sys.flags.isolated and sys.dont_write_bytecode
           and Path.cwd() == ROOT, "snapshot setup requires isolated Python 3.9 or later in the checkout")
    B.directory_fact(out, private=True)
    B.write(out / ".bin/before-build.json", B.frame({"inventories": source_facts(),
        "code": {str(HERE / name): B.digest_fact(HERE / name) for name in CODE_FILES}}))


def prepare_output(supplied):
    """Reserve the caller's production output before any binary is built."""
    os.umask(0o077)
    try:
        check_entry(os.environ)
        path = Path(supplied)
        if os.path.lexists(path):
            raise Usage(f"output directory already exists: {path}")
        out = path.resolve()
        support = Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library/Application Support"
        forbidden = (ROOT / "Sources", ROOT / "Tests", *(support / name for name in SUPPORT))
        B.need(not any(out == tree or tree in out.parents for tree in forbidden), "unsafe snapshot output path")
        out.parent.mkdir(parents=True, exist_ok=True)
        with B.directory(out.parent) as parent:
            try:
                os.mkdir(out.name, mode=0o700, dir_fd=parent)
            except FileExistsError as error:
                raise Usage(f"output directory already exists: {path}") from error
        B.private_dir(out / ".bin")
        before_build(out)
        print(out)
    except Usage as error:
        print(error, file=sys.stderr)
        return 64
    except Exception as error:
        print(f"ERROR: unable to freeze snapshot inputs: {error}", file=sys.stderr)
        return 70
    return 0


def exact_catalog(log):
    records = [line[len("ORDERED-CATALOG "):].encode() for line in B.lines(log)
               if line.startswith("ORDERED-CATALOG ")]
    events = [line for line in B.lines(log) if line.startswith(("◇ ", "✔ ", "✘ ", *B.SKIPS))]
    labels = ("✔ Test orderedFamilyCatalog()", "✔ Suite SerialTests", "✔ Test run with 1 test in 1 suite")
    B.need(len(records) == 1 and events[:3] == ["◇ Test run started.", "◇ Suite SerialTests started.",
           "◇ Test orderedFamilyCatalog() started."] and len(events) == 6
           and all(re.fullmatch(re.escape(label) + " passed after " + B.DURATION + r" seconds\.", event)
                   for label, event in B.strict_zip(labels, events[3:])), "unverified ordered catalog export")
    return records[0]


def execute_range(input_path, receipt):
    E.install_signals()
    config, intents = E.live_config(input_path)
    _, _, _, version = B.ordered_inputs_version(config)
    B.need(version == 1 and intents == [B.FAMILY_INTENT] and config.get("familyDiagnostic") is True
           and not {"parallelDrawing", "drawHelperRoot", "protectedComparison"}.intersection(config),
           "invalid serial family range admission")
    script, recovery = (HERE / f"snapshot_order_{name}.py" for name in ("runner", "recovery"))
    descriptor, pin = ORDER.session_descriptor(B, config, script, recovery)
    runner = ORDER.SerialRun(E, config, descriptor, pin, script, recovery)
    status = runner.run(local("snapshot_order_recovery").OrderedRecovery,
                        E.local("snapshot_engine_coordinator"), fresh=True)
    B.need(status == 0 and runner.completion is not None, f"ordered owner stopped with status {status}")
    B.check_interruption()
    B.write(receipt, runner.completion)


class Supervisor:
    def __init__(self, out, process, patterns):
        self.out, self.process, self.patterns = out, process or "swiftpm-testing-helper", patterns
        self.matches = prefs_match(patterns)
        owner = os.environ.get("MAC_LOCK_OWNER")
        self.owner = owner
        self.outer_lock = None
        self.base = Path(tempfile.mkdtemp(prefix="moonport-snapshots-", dir="/private/tmp"))
        self.python = str(Path(sys.executable).resolve(strict=True))
        self.env = {"PATH": PATH, "LC_CTYPE": "C.UTF-8"}
        self.children = []
        self.keep = None
        self.meter = METER.Meter(interrupt=lambda: os.kill(os.getpid(), signal.SIGTERM))
        self.sequence = 0

    def check(self):
        B.check_interruption()
        self.meter.checkpoint()

    @contextmanager
    def job(self, name, timeout=JOB_LIMIT, *, commit=None):
        self.sequence += 1
        with self.meter.job(name, self.base / f"meter-{self.sequence:03d}.json", timeout, commit=commit) as evidence:
            self.check()
            yield evidence
            self.check()

    def start(self, argv, **kwargs):
        self.check()
        child = subprocess.Popen(argv, env=kwargs.pop("env", self.env), stdin=subprocess.DEVNULL, **kwargs)
        self.children.append(child)
        return child

    def command(self, argv, *, timeout=15, stream=None, env=None, allowed=(0,), executable=None):
        destination = stream if stream is not None else subprocess.PIPE
        child = self.start(argv, executable=executable, stdout=destination, stderr=subprocess.STDOUT, env=env or self.env)
        until = time.monotonic() + timeout
        while True:
            self.check()
            B.need(time.monotonic() < until, f"timeout running {argv[0]}")
            try:
                output, _ = child.communicate(timeout=0.1)
                break
            except subprocess.TimeoutExpired:
                pass
        detail = f"log {stream.name}" if stream is not None else repr(output)
        B.need(child.returncode in allowed, f"command {argv[0]} exited {child.returncode}: {detail}")
        return child.returncode, output

    def metadata(self, *argv, missing=None):
        status, data = self.command(argv, allowed=(0,) if missing is None else (0, 1))
        if status:
            return missing
        return " ".join(data.decode("utf-8", "strict").split())

    def check_lock(self):
        if self.owner is not None:
            self.outer_lock = LOCK.verify_outer(LOCK.LOCK_ROOT, self.owner, os.getpid(), expected=self.outer_lock)

    def frozen_membership(self):
        self.check()
        B.need(source_facts() == self.built["inventories"], "source or reference membership changed")
        for path, pin in self.pins.items():
            B.need(B.digest_fact(path) == pin, "changed frozen build input " + path)
        actual = {str(path) for path in E.walk_files(self.bundle_root)}
        B.need(actual == self.bundle_members, "built test bundle membership changed")

    def plan(self):
        self.check_lock()
        self.built = B.parse(B.read(self.out / ".bin/before-build.json"))
        self.tools = {name: self.out / ".bin" / name for name in ("vbtool", "preflight", "check")}
        swift = Path(self.metadata("/usr/bin/xcrun", "--find", "swift")).resolve(strict=True)
        self.helper = (swift.parents[1] / "libexec/swift/pm/swiftpm-testing-helper").resolve(strict=True)
        platform = self.metadata("/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-platform-path") + "/Developer"
        self.frameworks = f"{platform}/Library/Frameworks:{platform}/Library/PrivateFrameworks"
        self.libraries = platform + "/usr/lib"
        self.bundle_root = ROOT / ".build/out/Products/Debug/MoonportTests.xctest"
        self.bundle = self.bundle_root / "Contents/MacOS/MoonportTests"
        self.bundle_members = {str(path) for path in E.walk_files(self.bundle_root)}
        executables = (self.helper, self.bundle, *self.tools.values())
        B.need(all(os.access(path, os.X_OK) for path in executables), "missing executable in snapshot build")
        # Framework Python can load a separate image from the canonical launcher we invoke.
        python_image = LOCK.process_arguments(os.getpid())["executable"]
        self.pins = dict(self.built["code"])
        self.pins.update((str(path), B.digest_fact(path))
                         for path in {*self.bundle_members, str(self.helper), self.python, python_image, *self.tools.values()})
        self.frozen_membership()
        self.inventories = B.private_dir(self.base / "inventories")
        for kind, members in self.built["inventories"].items():
            path = self.inventories / f"{kind}.tsv"
            B.write(path, E.tsv((pin["sha256"], name) for name, pin in members.items()))
            E.read_inventory(set(members), path, ROOT)
            self.pins[str(path)] = B.digest_fact(path)
        home = fenced_home(self.base / "catalog-home")
        env = self.worker_environment(home)
        env.update(SNAPSHOT_EXPORT_ORDERED="1", TMPDIR=str(B.private_dir(self.base / "catalog-temp")))
        export_path = self.base / "catalog.log"
        selector = r"^MoonportTests\.SerialTests/orderedFamilyCatalog\(\)/SnapshotOrderedFamilies\.swift:[0-9]+:[0-9]+$"
        with export_path.open("xb") as log:
            self.command(B.helper_vector(str(self.bundle), selector, worker=True),
                         executable=self.helper, stream=log, env=env, timeout=JOB_LIMIT)
        raw = exact_catalog(B.read(export_path))
        self.catalog = self.base / "catalog.json"
        B.write(self.catalog, raw)
        self.pins[str(self.catalog)] = B.digest_fact(self.catalog)
        plans, names = named_plan(HERE, raw, self.patterns)
        for plan in plans:
            data = plan.pop("projection")
            if data is not None:
                plan["schedule"] = self.base / (plan["identity"]["name"] + ".schedule.json")
                B.write(plan["schedule"], data)
                self.pins[str(plan["schedule"])] = B.digest_fact(plan["schedule"])
        B.write(self.base / "routing.json", B.frame([plan["identity"] for plan in plans]))
        self.freeze_environment()
        return plans, names

    def worker_environment(self, home):
        return dict(self.env, HOME=str(home), CFFIXED_USER_HOME=str(home), DYLD_FRAMEWORK_PATH=self.frameworks,
                    DYLD_LIBRARY_PATH=self.libraries, __CF_USER_TEXT_ENCODING=f"0x{os.getuid():X}:0:0")

    def freeze_environment(self):
        def setting(domain, name, missing):
            return self.metadata("/usr/bin/defaults", "read", domain, name, missing=missing)

        helper_sha = self.pins[str(self.helper)]["sha256"]
        values = [socket.gethostname(), pwd.getpwuid(os.getuid()).pw_name,
                  self.metadata("/usr/bin/sw_vers", "-productVersion"),
                  self.metadata("/usr/bin/xcodebuild", "-version"), self.metadata("/usr/bin/xcrun", "swift", "--version"),
                  str(self.helper), helper_sha, self.process, "2x",
                  setting("com.apple.universalaccess", "reduceTransparency", "0"),
                  setting("com.apple.universalaccess", "increaseContrast", "0"),
                  setting("-g", "AppleAccentColor", "multicolor"), setting("-g", "AppleShowScrollBars", "unset"),
                  setting("-g", "AppleLocale", "unset"), setting("-g", "AppleICUDateFormatStrings", "unset"),
                  self.frameworks, self.libraries, ",".join(token.encode().hex() for token in B.PINS),
                  "candidate", "0", "channel_tolerance=24 max_changed_pixels=0",
                  f"SNAPSHOT-ENV: process={self.process} effective AppleLocale=en_US app-domain AppleLocale=unset",
                  'SNAPSHOT-ENV: current=en_US autoupdating=en_US languages=["en-US"] time=3:00 AM date=01.01.1970 firstWeekday=1 decimal=. grouping=,',
                  "SNAPSHOT-ENV: language choice was en, pinned to en",
                  "SNAPSHOT-ENV: language choice restored to en"]
        path = self.inventories / "environment.tsv"
        B.write(path, E.tsv(B.strict_zip(B.ENV_KEYS, values)))
        self.pins[str(path)] = B.digest_fact(path)
        self.environment_facts = dict(B.strict_zip(B.ENV_KEYS, values))

    def build_provenance(self):
        _, raw = self.command([self.tools["vbtool"], "screen"])
        screen, = B.lines(raw)
        values = self.environment_facts
        with (self.out / "build-info.txt").open("a", encoding="utf-8") as log:
            print(f"screen_wh_scale_vx_vy_vw_vh: {screen}", file=log)
            print(f"reduce_transparency: {values['reduceTransparency']}", file=log)
            print(f"increase_contrast: {values['increaseContrast']}", file=log)
            print(f"accent_color: {values['accent']}", file=log)
            print(f"scrollbars: WhenScrolling (pinned in-process via argument domain; global={values['scrollbars']})", file=log)
            print("locale: pinned on the test command line: " + " ".join(B.PINS)
                  + f" (global AppleLocale={values['localeGlobal']}; global AppleICUDateFormatStrings={values['dateFormatGlobal']})",
                  file=log)
        self.pins[str(self.out / "build-info.txt")] = B.digest_fact(self.out / "build-info.txt")

    def guard(self, label, *, initial=False):
        preflight = self.tools["preflight"]
        B.need(B.digest_fact(preflight) == self.pins[str(preflight)], "changed preflight executable")
        code, raw = self.command([preflight], allowed=(0, 3))
        _, source = self.command(["/usr/bin/pmset", "-g", "batt"])
        _, settings = self.command(["/usr/bin/pmset", "-g"])
        day = self.metadata("/bin/date", "+%F %Z %z") + "\n"
        B.write(self.base / (label + ".preflight.log"), raw + day.encode() + source + settings)
        scale = re.search(rb"(?:^| )scale=([0-9.]+)", raw)
        if initial and scale is not None and float(scale[1]) != 2:
            raise Scale(f"main display is {scale[1].decode()}x; references are 2x — make a Retina display the main display")
        GUARD.check_observations(raw.decode(), day, day, source.decode())
        B.need(code == 0 and re.findall(rb"^\s*lowpowermode\s+([01])\s*$", settings, re.M) in ([b"0"], [b"1"]),
               "preflight or power settings failed")
        return day

    def assertion_rows(self):
        _, data = self.command(["/usr/bin/pmset", "-g", "assertions"], timeout=5)
        return GUARD.assertion_rows(data.decode(), self.keep.pid)

    def check_awake(self, label, acquire=False):
        for _ in range(12 if acquire else 1):
            rows = self.assertion_rows()
            try:
                B.need(self.keep.poll() is None, "caffeinate process exited during capture")
                GUARD.require_assertions(rows, full=acquire)
            except (B.Invalid, ValueError):
                if not acquire:
                    raise
                time.sleep(0.2)
            else:
                B.write(self.base / (label + ".assertions.log"), ("\n".join(rows) + "\n").encode())
                return
        raise B.Invalid(f"caffeinate assertions missing at {label}: {rows!r}")

    def release_awake(self):
        if self.keep.poll() is None:
            self.keep.terminate()
        self.keep.wait(timeout=5)
        rows = self.assertion_rows()
        B.write(self.base / "caffeinate-release.json", B.frame({"pid": self.keep.pid,
                 "exit": self.keep.returncode, "assertions": rows}))
        B.need(not rows, "caffeinate assertions remain after exit")

    def range_inputs(self, plan, day):
        name = plan["identity"]["name"]
        tree = B.private_dir(self.base / name)
        engine = B.private_dir(tree / "session")
        shared = fenced_home(tree / "shared-home")
        guards = B.private_dir(tree / "guards")
        guard_cwd = B.private_dir(tree / "guard-cwd")
        for item in GUARD_FILES:
            shutil.copy2(HERE / item, guards / item)
            B.need(B.digest_fact(guards / item)["sha256"] == self.pins[str(HERE / item)]["sha256"], "guard copy differs")
        preflight = guards / "preflight"
        shutil.copy2(self.tools["preflight"], preflight)
        B.need(B.digest_fact(preflight)["sha256"] == self.pins[str(self.tools["preflight"])]["sha256"], "preflight copy differs")
        if self.outer_lock is not None:
            B.write(guards / "outer-lock.json", B.frame(self.outer_lock))
        B.write(guards / "job-start.txt", day.encode())
        B.write(guards / "caffeinate.json", B.frame(self.awake_process))
        descriptor = tree / "snapshot-order-session.json"
        tests = ROOT / "Tests/MoonportTests"
        versions = {"build": self.pins[str(self.bundle)]["sha256"],
                    "worker": self.built["inventories"]["source"][str((tests / "SnapshotBatteryWorker.swift").relative_to(ROOT))]["sha256"],
                    "readiness": self.built["inventories"]["source"][str((tests / "SnapshotReadiness.swift").relative_to(ROOT))]["sha256"]}
        session = {"version": 1, "session": str(uuid.uuid4()), "scheduleID": plan["scheduleID"],
                   "versions": versions, "base": B.directory_fact(engine, private=True)}
        B.write(descriptor, B.frame(session))
        descriptor_pin = B.digest_fact(descriptor)
        end = B.deadline_now_ns() + JOB_LIMIT * 1000000000
        sec, frac = divmod(end, 1000000000)
        B.write(guards / "bench-deadline.txt", f"{sec}.{frac:09d}\n".encode())
        pins = dict(self.pins)
        pins.update((str(path), B.digest_fact(path)) for path in (*guards.iterdir(), descriptor))
        guard = {name: [self.python, "-IB", str(guards / ("mac_lock.py" if name == "lock" else name + ".py"))]
                 for name in ("lock", "power", "locked", "watchdog")}
        guard.update(cwd=str(guard_cwd), preflight=str(preflight), day=day.strip(), deadlineEpoch=int(time.time()) + JOB_LIMIT,
                     selectionDeadlineNS=end, deadlineNS=end)
        environment = self.worker_environment(shared)
        del environment["CFFIXED_USER_HOME"]
        raw = {"version": 2, "ordered": {"catalog": str(self.catalog), "schedule": str(plan["schedule"]),
               "first": plan["first"], "count": plan["count"]}, "cwd": str(ROOT), "helper": str(self.helper),
               "bundleRoot": str(self.bundle_root), "bundle": str(self.bundle), "comparator": str(self.tools["vbtool"]),
               "check": str(self.tools["check"]), "python": self.python, "pins": pins, "environment": environment,
               "comparisonEnvironment": {"HOME": str(shared)},
               "inventories": {kind: str(self.inventories / (kind + ".tsv")) for kind in ("environment", "source", "references")},
               "guard": guard, "selection": {"mode": "fresh", "proof": None}, "sharedHome": B.directory_fact(shared, private=True)}
        B.ordered_inputs(raw)
        binding = tree / "input-binding.json"
        B.write(binding, B.frame({"version": 1, "inputSHA": B.sha(B.frame(raw)), "intents": [B.FAMILY_INTENT]}))
        raw["approval"] = {"path": str(binding), "sha256": B.digest_fact(binding)["sha256"]}
        input_path = tree / "live-inputs.json"
        B.write(input_path, B.frame(raw))
        return tree, input_path, session, descriptor_pin

    def capture(self, plans):
        receipts = []
        with self.job("capture acquisition"):
            self.guard("initial", initial=True)
            self.build_provenance()
            self.keep = self.start(["/usr/bin/caffeinate", "-diu", "-w", str(os.getpid())])
            self.check_awake("acquire", acquire=True)
            self.awake_process = {"pid": self.keep.pid,
                                  "start": self.metadata("/bin/ps", "-p", str(self.keep.pid), "-o", "lstart=")}
        for plan in plans:
            name = plan["identity"]["name"]
            with self.job(name, RANGE_LIMIT) as evidence:
                self.frozen_membership()
                self.check_lock()
                self.check_awake(name + "-before")
                day = self.guard(name + "-before")
                tree, input_path, session, descriptor_pin = self.range_inputs(plan, day)
                receipt = tree / "receipt.json"
                code = ("import runpy,sys; m=runpy.run_path(sys.argv[1]); "
                        "m['execute_range'](sys.argv[2], sys.argv[3])")
                with (tree / "range.log").open("xb") as log:
                    status, _ = self.command([self.python, "-IB", "-c", code, str(HERE / "snapshot_default.py"),
                                              str(input_path), str(receipt)], stream=log, timeout=RANGE_LIMIT,
                                             env=dict(self.env, MACDASH_LIVE="1"))
                evidence["exit"] = status
                self.check_awake(name + "-after")
                self.guard(name + "-after")
                self.check_lock()
                raw, pin = B.file_fact(receipt)
                value = B.parse(raw)
                B.need(value["descriptor"] == session and B.digest_fact(descriptor_pin["path"]) == descriptor_pin,
                       "receipt not from planned range")
                receipts.append(pin)
        with self.job("capture release"):
            self.release_awake()
        return receipts

    def verified_groups(self, plans, receipts):
        for plan, pin in B.strict_zip(plans, receipts):
            raw, actual = B.file_fact(pin["path"])
            B.need(actual == pin, "changed verified range receipt")
            groups = ORDER.verify_receipt(E, B.parse(raw))
            B.need([[entry["state"] for entry in entries] for entries, _ in groups] ==
                   [group["states"] for group in plan["groups"]], "acknowledged draw order differs from plan")
            yield from groups

    @contextmanager
    def sheet_producer(self, results, title, start, count):
        strip = self.base / f"strip-{start}.rgba"
        log_path = self.base / f"strip-{start}.log"
        with log_path.open("xb") as log:
            self.command([self.tools["vbtool"], "sheet", "--results", results.stage / "sheet-results.tsv",
                          "--ref", results.refs, "--norm", results.stage / "current", "--diff", results.stage / "diff",
                          "--title", title, "--out", strip, "--strip-start", str(start), "--strip-count", str(count)],
                         timeout=JOB_LIMIT, stream=log)
        try:
            with strip.open("rb") as data:
                yield data
        finally:
            strip.unlink()

    def assemble(self, plans, names, receipts):
        with self.job("public snapshot rows"):
            results = RESULTS.Results(E, self.out, names, self.patterns, self.matches, self.built["inventories"]["references"])
            order = results.collect(self.verified_groups(plans, receipts), self.check)
            B.write(self.base / "execution.json", B.frame(order))
        if results.differences:
            commit, = [line.split(": ", 1)[1] for line in B.lines(B.read(self.out / "build-info.txt"))
                       if line.startswith("git_commit: ")]
            scope = " FILTERED only='" + " ".join(self.patterns) + "'" if self.patterns else ""
            title = f"snapshots {datetime.now():%Y-%m-%d %H:%M} {commit}{scope}"
            results.staged["contact-sheet.png"] = RESULTS.stream_sheet(
                B, results.stage / "contact-sheet.png", len(results.differences),
                lambda start, count: self.sheet_producer(results, title, start, count),
                lambda start: self.job(f"sheet strip {start}"), self.check)
        with self.job("publication verification"):
            self.frozen_membership()
            for _ in self.verified_groups(plans, receipts):
                self.check()
            results.verify(self.check)
            self.check_lock()
            B.need(not self.meter.surviving(), "owned subprocess survived snapshot assembly")
        return results

    def run(self):
        B.write(self.out / ".bin/private-evidence.txt", (str(self.base) + "\n").encode())
        try:
            with self.meter:
                with self.job("snapshot planning"):
                    plans, names = self.plan()
                receipts = self.capture(plans)
                results = self.assemble(plans, names, receipts)
                results.publish(E.local("snapshot_engine_coordinator"), self.check,
                                lambda commit: self.job("snapshot publication", commit=commit))
        except BaseException as error:
            failure = self.meter.first_failure
            self.record_failure(failure if failure is not None else error)
            if failure is not None:
                raise METER.Stopped(failure) from error
            raise
        return results.summary()

    def record_failure(self, error):
        secondary = []
        teardown = None
        try:
            retained = () if self.keep is None else (self.keep.pid,)
            teardown = self.meter.teardown(lambda: [child.poll() for child in self.children], retained=retained)
            if teardown["survivors"]:
                secondary.append(f"owned descendants survive: {teardown['survivors']}")
        except Exception as failure:
            secondary.append(f"process cleanup: {failure}")
        if self.keep is not None:
            try:
                if self.keep.poll() is None:
                    self.keep.terminate()
                    try:
                        self.keep.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        self.keep.kill()
                        self.keep.wait(timeout=5)
                rows = subprocess.check_output(["/usr/bin/pmset", "-g", "assertions"], env=self.env, timeout=5).decode()
                B.need(self.keep.poll() is not None and f"pid {self.keep.pid}(caffeinate)" not in rows,
                       "caffeinate failed release after stop")
            except Exception as failure:
                secondary.append(f"assertion cleanup: {failure}")
        B.write(self.base / "stop.json", B.frame({"reason": str(error), "teardown": teardown, "secondary": secondary}))
        for failure in secondary:
            print(failure, file=sys.stderr)


def main(args):
    os.umask(0o077)
    E.install_signals()
    supervisor = None
    try:
        B.need(sys.version_info >= (3, 9) and sys.flags.isolated and sys.dont_write_bytecode and Path.cwd() == ROOT,
               "snapshot launcher requires isolated Python 3.9 or later in the checkout")
        check_entry(os.environ)
        if len(args) < 2 or not Path(args[0]).is_absolute() or (args[1] and not re.fullmatch(
                r"MoonportTests\.[A-Za-z0-9._-]+", args[1])):
            raise Usage("invalid snapshot launcher operands")
        out = Path(args[0])
        B.directory_fact(out, private=True)
        supervisor = Supervisor(out, args[1], args[2:])
        return supervisor.run()
    except (Usage, Scale) as error:
        print(error, file=sys.stderr)
        return 64 if isinstance(error, Usage) else 65
    except Exception as error:
        print(f"ERROR: {error}", file=sys.stderr)
        if supervisor is not None:
            print(f"Private snapshot evidence: {supervisor.base}", file=sys.stderr)
        return 70


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

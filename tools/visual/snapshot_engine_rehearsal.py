"""Offline process doubles and independent expectations for the engine check."""

import base64
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import socket
import struct
import subprocess
import sys
import time
import uuid
import zlib


SCRIPT = str(Path(__file__).resolve())
DARK_RAW = "content-battery-raw-dark"
DARK_NORMAL = "content-battery-normal-dark"
FAMILY_STORAGE = "content-storage-bars-dark"
FAMILY_PHONE = "content-iphone-import-dark"
FAMILY_ORDER = [FAMILY_STORAGE, FAMILY_PHONE, FAMILY_STORAGE]
ORDERED_MARKER = "families-ordered-v1"
ORDERED_PHONE = "content-iphone-import-light"
ORDERED_RAW = "content-battery-raw-light"
ORDERED_BACKDROP = "content-backdrop-window-dark"
ORDERED_STORAGE = "content-storage-content-620-ru-dark"
ORDERED_GROUPS = [[ORDERED_PHONE, ORDERED_RAW, ORDERED_PHONE], [ORDERED_BACKDROP, ORDERED_STORAGE]]
COLLECTION_STATES = [ORDERED_RAW, ORDERED_BACKDROP, ORDERED_STORAGE]
COLLECTION_FAULTS = ("collect-unequal", "collect-dirty", "collect-clean")
TEST = "liveCanaryIsolatedWorker()"
ID = "MoonportTests.SerialTests/liveCanaryIsolatedWorker()/SnapshotBatteryWorker.swift:389:5"
PROCESS = "SNAPSHOT-ENV: process=swiftpm-testing-helper effective AppleLocale=en_US app-domain AppleLocale=unset"
LOCALE = 'SNAPSHOT-ENV: current=en_US autoupdating=en_US languages=["en-US"] time=3:00 AM date=01.01.1970 firstWeekday=1 decimal=. grouping=,'
PIN = "SNAPSHOT-ENV: language choice was en, pinned to en"
RESTORE = "SNAPSHOT-ENV: language choice restored to en"
ENV_LINES = [PROCESS, LOCALE, PIN, RESTORE]
EXPECTED_PINS = [
    "-AppleLocale", "en_US", "-AppleLanguages", "(en-US)",
    "-AppleICUDateFormatStrings", '{ 1 = "dd.MM.y"; }', "-AppleICUTimeFormatStrings", "{ }",
    "-AppleICUForce24HourTime", "NO", "-AppleICUForce12HourTime", "NO", "-AppleFirstWeekday", "{ }",
    "-AppleMinDaysInFirstWeek", "{ }", "-AppleICUNumberSymbols", "{ }",
]
SUITES = ["SerialTests", "SnapshotTests", "IPhoneTileMenuGlyphSnapshotTests", "IPhoneTileMenuLayoutTests"]
TESTS = [
    "inkIsCentredAndSized()", "panelAnchorAtRest()", "panelAnchorLiftedFollowsTilePose()",
    "contentStates()", "scrollerStyleIsOverlay()", "formattingLocaleIsEnUS()",
    "captureOfMissingWindowThrows()", "flatImageCountsAsBlank()",
]
READINESS_STOP = "snapshot readiness comparing samples at 3 ns: captures differ (last difference: guarded PNG bytes differ)"
REMOVE_STOP = "Raw directory removal failed"
BODY_STOP = "capture of window 12 is one flat colour (blank)"
CAPTURE_BODY_FAULTS = ("capture-body-before-read", "capture-body-after-read", "capture-body-after-read-swap")
WORKER_PATH_EOF = ("worker-path-eof-before-begin", "worker-path-eof-before-observed", "worker-path-eof-queued-start")
SELECTION_RESIDUE = ("selection-failure-unsafe-extra", "selection-failure-file-binding")
RAW_MISMATCHES = ("first-raw-mismatch", "later-raw-mismatch")
COMPARATOR_INTERRUPTS = ("comparator-cancel", "outer-cancel", "comparator-timeout", "comparator-leader-first",
                         "comparator-post-spawn", "comparator-kill")
COMPARATOR_OUTPUT_FAULTS = ("comparator-exit", "missing-results", "bad-header", "missing-lf", "bad-row",
                            "extra-row", "unexpected-member")


def ensure(value, message):
    if not value:
        raise AssertionError(message)


def data(obj):
    return (json.dumps(obj, sort_keys=True, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def new_id():
    return str(uuid.uuid4()).upper()


def put(path, raw):
    with Path(path).open("xb") as handle:
        ensure(handle.write(raw) == len(raw), "short dummy file write")


def bind(path, base=None):
    info = Path(path).lstat()
    return {"path": str(path.relative_to(base) if base else path), "device": info.st_dev, "inode": info.st_ino}


def result_footer(state):
    return f"# only: {state}\n# complete 1 states (filtered)\n"


def picture(state, drift=False, broken=False):
    def chunk(tag, raw):
        return struct.pack(">I", len(raw)) + tag + raw + struct.pack(">I", zlib.crc32(tag + raw))
    pen = 32 if state == DARK_NORMAL else 192
    raw = bytes([0, pen, 40, 120, 9, 39, pen, 0, 9, pen, 50, 24, 8, pen])
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0)) +
            (chunk(b"tEXt", b"note\0different PNG file") if drift else b"") +
            chunk(b"IDAT", b"not zlib" if broken else zlib.compress(raw)) + chunk(b"IEND", b""))


def start_log(worker=False):
    print("◇ Test run started.")
    print("↳ Testing Library Version: 2403")
    print("↳ Target Platform: arm64e-apple-macos14.0")
    if worker:
        print("◇ Suite SerialTests started.")
        print(f"◇ Test {TEST} started.")


def passed(name, kind):
    print(f"✔ {kind} {name} passed after 0.1 seconds.")


def success():
    passed(TEST, "Test")
    passed("SerialTests", "Suite")
    passed("with 1 test in 1 suite", "Test run")


def readiness(state):
    print(f"SNAPSHOT-READINESS\t{state}\tcandidate\t12\t2\t1\t1")


class CaptureBodyFailure(Exception):
    pass


class DummyPaths:
    def __init__(self, env):
        marker = env["MACDASH_ENGINE_PATHS"]
        ensure(marker == "v2:30:31:32", "wrong actual descriptor marker")
        self.input, self.output = 30, 31
        ensure(fcntl.fcntl(30, fcntl.F_GETFL) & (os.O_ACCMODE | os.O_APPEND) == os.O_RDONLY and
               fcntl.fcntl(31, fcntl.F_GETFL) & (os.O_ACCMODE | os.O_APPEND) == (os.O_WRONLY | os.O_APPEND),
               "wrong actual descriptor access")
        fcntl.fcntl(30, fcntl.F_SETFD, fcntl.FD_CLOEXEC)
        fcntl.fcntl(31, fcntl.F_SETFD, fcntl.FD_CLOEXEC)
        self.plan = json.loads(os.pread(30, os.fstat(30).st_size, 0))
        self.temp = Path(self.plan["temp"]["path"])
        self.family = env.get("MACDASH_FAMILY_WORKER") in ("families-v1", ORDERED_MARKER)
        self.index = 0
        self.seq = 0
        self.observer = socket.socket(fileno=32)
        self.observer.set_inheritable(False)
        ensure(self.observer.family == socket.AF_UNIX and
               self.observer.getsockopt(socket.SOL_SOCKET, socket.SO_TYPE) == socket.SOCK_STREAM and
               env.get("MACDASH_WORKER_FD") not in ("30", "31", "32"), "wrong actual observer socket")
        self.observer.getpeername()

    def exchange(self, step, action, actual, index):
        self.seq += 1
        request = {key: self.plan[key] for key in ("version", "run", "launch", "planSHA")}
        request.update(pid=os.getpid(), seq=self.seq, index=index, step=step, action=action)
        raw = data(dict(request, actual=actual))
        deadline = time.monotonic() + 5

        def remaining():
            value = deadline - time.monotonic()
            ensure(value > 0, "dummy observer exchange timed out")
            return value

        for fragment in (raw[:7], raw[7:]):
            self.observer.settimeout(remaining())
            self.observer.sendall(fragment)
        reply = b""
        while b"\n" not in reply:
            self.observer.settimeout(remaining())
            fragment = self.observer.recv(1024)
            ensure(fragment, "dummy observer reply EOF")
            reply += fragment
        ensure(json.loads(reply) == dict(request, decision="ack"), "dummy observer reply rejected or differs")

    def emit(self, action, actual, error=None):
        self.index += 1
        record = data(dict(self.plan, pid=os.getpid(), index=self.index, action=action,
                           actual=actual, result={"status": "ok" if error is None else "error", "error": error}))
        ensure(os.write(self.output, record) == len(record), "short dummy path write")
        self.exchange("appended", action, actual, self.index)

    def validate(self, action, output, fault=""):
        home = self.plan["home"]
        home_alias = dict(home, path=home["path"][len("/private"):])
        if fault == "wrong-home-receipt":
            home_alias["inode"] += 1
        self.emit(action, {"fixedHome": home["path"], "nsHome": home_alias, "fileManagerHome": home,
                           "environmentTemp": str(self.temp / "wrong") if fault == "family-wrong-temp" else str(self.temp),
                           "nativeTemp": "/offline-native-temp-not-used", "output": str(output)})

    def acquire(self):
        suffix = str(os.getpid()) + "." + new_id()
        path = self.temp / ("md-snap-batraw-" + suffix)
        path.mkdir(mode=0o700)
        receipt = bind(path)
        self.emit("raw-create", receipt)
        suite = "MoonportTests.settings." + suffix
        return {"directory": str(path), "device": receipt["device"], "inode": receipt["inode"], "suite": suite,
                "stored": True, "privateSettings": True}

    def remove(self, owner, fault=""):
        path = Path(owner["directory"])
        receipt = bind(path)
        if fault == "failed-raw-removal":
            self.emit("raw-remove", receipt, REMOVE_STOP)
        else:
            self.exchange("removing", "raw-remove", receipt, self.index + 1)
            path.rmdir()
            self.emit("raw-remove", receipt)

    def capture(self, png, missing=False, fault=""):
        directory = self.temp / ("capture-" + new_id())
        directory.mkdir(mode=0o700)
        cap = directory / ("md-wincap-" + new_id() + ".png")
        reserved = {"path": str(cap), "directory": bind(directory), "device": None, "inode": None, "length": None}
        self.emit("capture-destination", reserved)
        if missing:
            self.emit("capture-body", reserved, "screencapture -l 2147483647 exited 1: missing window")
            self.exchange("removing", "capture-remove", reserved, self.index + 1)
            directory.rmdir()
            self.emit("capture-remove", reserved, "failed missing-window cleanup" if fault == "missing-window-cleanup" else None)
            return
        put(cap, png)
        target = dict(reserved, **{k: v for k, v in bind(cap).items() if k != "path"}, length=len(cap.read_bytes()))
        if fault != "capture-body-before-read":
            self.emit("capture-read", target)
        if fault in CAPTURE_BODY_FAULTS:
            print(BODY_STOP, flush=True)
            self.emit("capture-body", reserved if fault == "capture-body-before-read" else target, BODY_STOP)
        if fault in ("observer-inode", "observer-link", "capture-body-after-read-swap"):
            original = self.temp / (directory.name + "-retained-original")
            cap.rename(original)
            if fault in ("observer-inode", "capture-body-after-read-swap"):
                put(cap, png)
            else:
                cap.symlink_to(original)
        elif fault == "observer-parent":
            directory.rename(self.temp / (directory.name + "-retained-parent"))
            directory.mkdir(mode=0o700)
            put(cap, png)
        elif fault == "observer-length":
            with cap.open("ab") as handle:
                handle.write(b"changed length")
        elif fault == "observer-path-eof":
            self.observer.close()
            raise AssertionError("dummy closed path observer before removal")
        elif fault == "observer-worker-eof":
            os.close(int(os.environ["MACDASH_WORKER_FD"]))
            time.sleep(20)
        self.exchange("removing", "capture-remove", target, self.index + 1)
        cap.unlink()
        directory.rmdir()
        if fault == "changed-capture-id":
            target["inode"] += 1
        self.emit("capture-remove", target)
        if fault in CAPTURE_BODY_FAULTS:
            raise CaptureBodyFailure(BODY_STOP)


def stage_outputs(path, state, png, fault=""):
    name = state + ".png"
    if fault == "wrong-raw-name":
        name = DARK_NORMAL + ".png"
    put(path / "current" / name, png)
    if fault == "extra-png":
        put(path / "current/extra.png", png)
    put(path / "rendered.tsv", (state + "\tok\n" + result_footer(state)).encode())
    put(path / "timing.txt", b"render_seconds: 0.0\n")
    return [dict(bind(path / name, path), length=len((path / name).read_bytes()), sha256=digest((path / name).read_bytes()))
            for name in ("current/" + name, "rendered.tsv", "timing.txt")]


def dummy_control(env, fault):
    paths = DummyPaths(env)
    state = env["MACDASH_SNAPSHOTS_ONLY"]
    out = Path(env["MACDASH_SNAPSHOTS"])
    index = int(out.name.rsplit("-", 1)[1])
    if index == 1 and fault == "helper-69":
        print("dummy helper returned 69")
        return 69
    if index == 1 and fault == "helper-signal":
        print("offline helper about to terminate by signal", flush=True)
        os.kill(os.getpid(), signal.SIGTERM)
    if index == 1 and fault == "helper-timeout":
        time.sleep(30)
    if index == 1 and fault == "control-failed":
        print("dummy control failed before setup")
        return 1
    start_log()
    for suite in SUITES:
        print(f"◇ Suite {suite} started.")
    print("◇ Test contentStates() started.")
    paths.validate("validate-control", out, fault)
    for line in ENV_LINES[:3]:
        print(line)
    png = picture(state, fault == "control-file-drift" and index == 2, fault == "invalid-idat-control" and index == 1)
    raw = paths.acquire() if state == DARK_RAW else None
    try:
        for _ in range(2):
            paths.capture(png, fault=fault if fault != "observer-worker-eof" else "")
    except CaptureBodyFailure:
        return 1
    if raw:
        paths.remove(raw)
    readiness(state)
    print(RESTORE)
    (out / "current").mkdir()
    stage_outputs(out, state, png)
    passed("contentStates()", "Test")
    for test in TESTS:
        if test == "contentStates()":
            continue
        print(f"◇ Test {test} started.")
        if test == "captureOfMissingWindowThrows()":
            paths.capture(png, missing=True, fault=fault)
        passed(test, "Test")
    for suite in reversed(SUITES):
        passed(suite, "Suite")
    passed("with 8 tests in 4 suites", "Test run")
    return 0


class Peer:
    def __init__(self, env):
        self.socket = socket.socket(fileno=int(env["MACDASH_WORKER_FD"]))
        self.input = self.socket.makefile("rb", buffering=0)
        authority = self.input.readline()
        self.plan = json.loads(authority)
        self.plan_sha = digest(authority)
        approval = json.loads(self.input.readline())
        self.ordered = env.get("MACDASH_FAMILY_WORKER") == ORDERED_MARKER
        if self.ordered:
            catalog_sha = approval.get("catalogSHA")
            ensure(type(catalog_sha) is str and re.fullmatch(r"[0-9a-f]{64}", catalog_sha)
                   and approval == {"planSHA": self.plan_sha, "catalogSHA": catalog_sha, "theme": self.plan["theme"],
                                    "states": [item["state"] for item in self.plan["items"]]},
                   "dummy got wrong ordered authority")
        else:
            ensure(approval == {"planSHA": self.plan_sha}, "dummy got wrong authority digest")
        self.seq = 0
        self.prefix = []

    def record(self, name, item, detail, fault=""):
        self.seq += 1
        envelope = {k: self.plan[k] for k in ("request", "run", "context", "launch", "slot", "generation", "attempt", "batch")}
        expanded = dict(item, theme=self.plan["theme"] if self.ordered else "dark", prefix=list(self.prefix)) if item else None
        value = dict(envelope, event=name, item=expanded, data=detail, seq=self.seq, pid=os.getpid(), planSHA=self.plan_sha)
        if fault == "wrong-pid":
            value["pid"] += 1
        if fault == "wrong-generation":
            value["generation"] = new_id()
        if fault == "wrong-prefix":
            value["item"]["prefix"] = [new_id()]
        return data(value)

    def emit(self, name, item, detail, fault=""):
        payload = self.record(name, item, detail, fault)
        if name == "body":
            # The first record is deliberately written in separate fragments.
            self.socket.sendall(payload[:11])
            self.socket.sendall(payload[11:])
        else:
            self.socket.sendall(payload)

    def reply(self, kind, item):
        response = self.input.readline()
        ensure(response and json.loads(response) == {"reply": kind, "seq": self.seq, "pid": os.getpid(),
                                                      "planSHA": self.plan_sha, "generation": self.plan["generation"],
                                                      "occurrence": item["occurrence"]}, "dummy observed incorrect barrier reply")
        if kind == "observed":
            self.prefix.append(item["occurrence"])


def phases_for(path, item, owner):
    state = item["state"]
    raw = state == DARK_RAW
    parts = path.parents
    chain = [parts[3], parts[2], parts[1], parts[0], path, path / "current"]
    yield "setup", {"directories": [bind(p) for p in chain], "homeVerified": True, "localePinned": True, "overlay": True}
    yield "didEnter", {"state": state, "seed": "en", "forced": True}
    yield "willPrepare", {"state": state, "sharedEffective": False, "sharedStored": "nil"}
    yield "willMakeBlock", {}
    yield "willSeed", {"role": "raw" if raw else "normal", "language": "en"}
    if not raw:
        yield "didSeed", {"directory": str(path / ("content-" + new_id()) / new_id()), "sharedSettings": True}
    yield "didPrepare", {"state": state, "models": 1, "display": "en", "raw": owner}
    yield "didBuild", {"state": state}
    yield "didPlace", {"state": state, "appearance": "dark", "scale": 2, "attached": True, "visible": False,
                       "trial": "candidate", "sentinelLive": True}
    yield "detached", {"bodies": 3, "hostRemoved": True, "windowClosed": True}
    yield "willWrite", {"trialRestored": True}
    yield "write", {}
    yield "fixtureCleanup", {"rawRemoved": raw, "suiteCleared": raw}
    yield "willRestore", {"poolDrained": True, "sentinelLive": True, "appearance": "dark", "survivors": 0}
    yield "didLeave", {"state": state, "poolDrained": True, "appearanceRestored": True, "rawRestored": True,
                       "effectiveRestored": True, "callbackCalls": 1}
    yield "dispatch", {"familyDisposal": True}
    yield "runFinish", {}
    yield "cleanup", {"scrollerRestored": True, "survivors": 0, "retiredBodies": 0, "bodies": 3, "callbackCalls": 1}


def stopped_log(peer, primary, secondary=None, state=None):
    peer.emit("terminal", None, {"result": "stopped", "first": primary, "secondary": [secondary] if secondary else []})
    issue = f"✘ Test {TEST} recorded an issue at SnapshotBatteryWorker.swift:379:5: "
    draw = primary["phase"] == "draw"
    if draw:
        issue = f"✘ Test {TEST} recorded an issue at SnapshotBatteryWorker.swift:384:6: "
        print(f"✘ Test {TEST} recorded an issue at SnapshotSupport.swift:340:29: Issue recorded")
        print(f"↳ {state}: snapshot failed, run stopped: " + primary["reason"].removeprefix(state + ": "))
        if state != ORDERED_BACKDROP:
            print(RESTORE)
    elif secondary:
        print(issue + "Issue recorded")
        print(f"↳ {state}: snapshot failed, run stopped: " + primary["reason"])
    if secondary:
        print("BATTERY-CLEANUP " + state + " secondary: " + secondary["reason"])
    causes = [primary] + ([secondary] if secondary else [])
    print(issue + "Caught error: " + "; ".join(f"{cause['phase']}: {cause['reason']}" for cause in causes))
    trailer = " failed after 0.1 seconds with " + ("2 issues." if draw or secondary else "1 issue.")
    print("✘ Test " + TEST + trailer)
    print("✘ Suite SerialTests" + trailer)
    print("✘ Test run with 1 test in 1 suite" + trailer)


def dummy_worker(env, fault):
    if env.get("MACDASH_FAMILY_WORKER") in ("families-v1", ORDERED_MARKER):
        return dummy_family_worker(env, fault)
    start_log(worker=True)
    peer = Peer(env)
    plan = peer.plan
    if fault == "missing-body":
        peer.emit("start", plan["items"][0], {})
        return 0
    if fault == "partial-frame":
        peer.socket.sendall(b'{"event":"body"')
        return 0
    if fault == "malformed-frame":
        peer.socket.sendall(b'{"event":false,"event":"body"}\n')
        return 0
    peer.emit("body", None, {})
    if fault == "duplicate-body":
        peer.emit("body", None, {})
        return 0
    if fault == "cut-0":
        sys.stdout.flush()
        os.kill(os.getpid(), signal.SIGTERM)
    output = Path(plan["out"])
    hold = output / plan["run"] / plan["generation"] / "1"
    paths = DummyPaths(env)
    paths.validate("validate-home", output)
    paths.validate("validate-temp", output)
    first_raw = None
    for item in plan["items"]:
        ordinal, state, occurrence = item["ordinal"], item["state"], item["occurrence"]
        if fault == "missing-final" and ordinal == 3:
            break
        identity_faults = ("wrong-pid", "wrong-generation", "wrong-prefix")
        if fault in ("worker-path-eof-before-begin", "worker-path-eof-queued-start"):
            paths.observer.close()
            start = peer.record("start", item, {})
            if fault == "worker-path-eof-queued-start":
                start += peer.record("start", item, {})
            peer.socket.sendall(start)
            peer.reply("begin", item)
            raise AssertionError("dummy received begin after path observer EOF")
        peer.emit("start", item, {}, fault if fault in identity_faults and ordinal == 2 else "")
        peer.reply("begin", item)
        if fault in ("witnessed-stop", "late-after-stop"):
            stopped_log(peer, {"phase": "setup", "reason": "deliberate offline setup failure"})
            if fault == "late-after-stop":
                peer.emit("terminal", None, {"result": "complete", "first": None, "secondary": []})
            return 1
        path = hold / occurrence
        (path / "current").mkdir(parents=True)
        paths.validate("validate-home", output)
        if fault in ("wrong-stage-chain", "cut-1"):
            hook, observation = next(phases_for(path, item, None))
            if fault == "wrong-stage-chain":
                observation["directories"][-1]["inode"] += 1
            peer.emit("phase", item, {"hook": hook, "observations": observation})
            if fault == "cut-1":
                sys.stdout.flush()
                os.kill(os.getpid(), signal.SIGTERM)
            return 0
        for line in ENV_LINES[:3]:
            print(line)
        print(f"BATTERY-SHARED-RAW prepare {state} effective=false stored=nil")
        owner = paths.acquire() if state == DARK_RAW else None
        if owner:
            suite = owner["suite"]
            directory = owner["directory"]
            raw_info = f"suite={suite} directory={directory} type=16384 device={owner['device']} inode={owner['inode']}"
            print("BATTERY-RAW-SETTINGS suite=" + suite + " effective=true")
            print("BATTERY-RAW-ACQUIRE " + raw_info + " stored=Optional(1)")
        probes = list(phases_for(path, item, owner))
        if fault == "dual-stop":
            for hook, observation in probes:
                if hook == "willWrite":
                    break
                peer.emit("phase", item, {"hook": hook, "observations": observation})
            paths.remove(owner, "failed-raw-removal")
            (path / "current").rmdir()
            path.rmdir()
            print(RESTORE)
            stopped_log(peer, {"phase": "detached", "reason": READINESS_STOP},
                        {"phase": "detached", "reason": REMOVE_STOP}, state)
            return 1
        byte_drift = fault in ("file-drift", "both-drift") and ordinal == 2
        png = picture(state, byte_drift, fault == "invalid-idat-worker" and ordinal == 2)
        if fault == "invalid-png" and ordinal == 2:
            png = b"invalid original PNG"
        for _ in range(2):
            paths.capture(png, fault=fault if ordinal == 1 else "")
        file_fault = fault if ordinal == 3 and fault == "wrong-raw-name" or ordinal == 2 and fault == "extra-png" else ""
        files = stage_outputs(path, state, png, file_fault)
        readiness(state)
        if owner:
            print("BATTERY-RAW-BEFORE-REMOVE " + raw_info + " stored=Optional(1)")
            paths.remove(owner)
            print(f"BATTERY-RAW-REMOVE suite={suite} directory={directory} stored=nil")
        print(RESTORE)
        phases = probes if fault != "early-ready" else probes[:-1]
        if fault == "missing-phase" and ordinal == 1:
            phases = [p for p in phases if p[0] != "didEnter"]
        # Coalesced writes contain only phases within the same granted occurrence.
        batched = b"".join(peer.record("phase", item, {"hook": hook, "observations": observation})
                           for hook, observation in phases)
        peer.socket.sendall(batched)
        if fault == "cut-2":
            sys.stdout.flush()
            os.kill(os.getpid(), signal.SIGTERM)
        paths.validate("validate-home", output)
        sample = {"source": "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint", "pid": os.getpid(),
                  "ordinal": ordinal, "status": 0, "bytes": 1234, "errno": None}
        print(f"BATTERY-WORKER-FOOTPRINT source={sample['source']} pid={sample['pid']} ordinal={ordinal} status=0 bytes=1234 errno=-")
        if ordinal == 1:
            first_raw = files[0]["inode"]
        if ordinal == 3 and fault == "old-first-raw":
            files[0]["inode"] = first_raw
        ready = {"hooks": [hook for hook, _ in probes], "files": files, "sample": sample, "retire": ordinal == 3,
                 "retirementTurns": 3 if ordinal == 3 else 0,
                 "counts": {"attach": 1, "admit": 1, "bodies": 3, "retiredBodies": 0, "callbackCalls": 1,
                            "survivors": 0, "poolDrains": 2, "fixtureCleanups": 1, "leaves": 1}}
        complete = {"result": "complete", "first": None, "secondary": []}
        recorded_ready = peer.record("ready", item, ready)
        sys.stdout.flush()
        if ordinal == 3 and fault == "no-final-observed":
            peer.socket.sendall(recorded_ready + peer.record("terminal", None, complete))
            return 0
        if ordinal == 1 and fault == "duplicate-ready":
            peer.socket.sendall(recorded_ready + peer.record("ready", item, ready))
            return 0
        if ordinal == 1 and fault == "worker-path-eof-before-observed":
            paths.observer.close()
        peer.socket.sendall(recorded_ready)
        peer.reply("observed", item)
        ensure(fault != "worker-path-eof-before-observed", "dummy received observed after path observer EOF")
        if fault.startswith("cut-3"):
            if fault == "cut-3-partial-in":
                peer.socket.sendall(b'{"event":')
            elif fault == "cut-3-ambiguous-in":
                peer.socket.sendall(b'?')
            elif fault == "cut-3-malformed-in":
                peer.socket.sendall(b'{!!')
            elif fault == "cut-3-outbound-like-in":
                peer.socket.sendall(b'{"reply":"begin"')
            elif fault == "cut-3-wrong-wrapper":
                peer.socket.sendall(b'{"event":')
            elif fault == "cut-3-canonical-in":
                incoming = peer.record("start", plan["items"][1], {})
                header, separator, _ = incoming.partition(b',"data":{')
                ensure(separator, "canonical incoming frame lacked the data member")
                peer.socket.sendall(header + separator)
            sys.stdout.flush()
            os.kill(os.getpid(), signal.SIGTERM)
    if fault == "no-terminal":
        return 0
    if fault in ("extra-stage", "unexpected-member"):
        (hold / new_id()).mkdir()
    terminal = {"result": "complete", "first": None, "secondary": []}
    peer.emit("terminal", None, terminal)
    if fault == "late-frame":
        peer.emit("terminal", None, terminal)
    if fault == "skipped-worker":
        print(f"➜ Test {TEST} skipped.")
    success()
    return 0


def dummy_family_worker(env, fault):
    peer = Peer(env)
    paths = DummyPaths(env)
    plan = peer.plan
    states = [item["state"] for item in plan["items"]]
    groups = [[state] for state in COLLECTION_STATES] if fault in COLLECTION_FAULTS else ORDERED_GROUPS
    ensure(plan["request"] == "families-v1" and peer.plan_sha == paths.plan["planSHA"]
           and (states in groups if peer.ordered else states == FAMILY_ORDER), "dummy family plan differs")
    root = Path(plan["out"])
    start_log(worker=True)
    peer.emit("body", None, {})
    paths.validate("validate-home", root)
    paths.validate("validate-temp", root, fault)
    first = None
    for item in plan["items"]:
        ordinal, state = item["ordinal"], item["state"]
        if ordinal == 2 and fault == "family-collapsed":
            break
        if ordinal == 2 and fault == "family-swapped":
            peer.emit("start", plan["items"][2], {})
            peer.reply("begin", plan["items"][2])
            return 1
        peer.emit("start", item, {})
        peer.reply("begin", item)
        if ordinal == 2 and fault == "family-stopped":
            issue = {"phase": "prepare", "reason": "inert iPhone setup failed after begin"}
            cleanup = {"phase": "rollback", "reason": "inert iPhone cleanup failed"}
            stopped_log(peer, issue, cleanup, state)
            return 1
        path = root / plan["run"] / plan["generation"] / "1" / item["occurrence"]
        if ordinal == 1:
            for folder in list(reversed(tuple(path.parents)[:3])):
                folder.mkdir(mode=0o700)
        path.mkdir(mode=0o700)
        (path / "current").mkdir(mode=0o700)
        paths.validate("validate-home", root)
        print(PROCESS, LOCALE, sep="\n")
        if not peer.ordered or state != ORDERED_BACKDROP:
            print(PIN)
        importing = state == (ORDERED_PHONE if peer.ordered else FAMILY_PHONE)
        raw = paths.acquire() if peer.ordered and state == ORDERED_RAW else None
        if state == FAMILY_STORAGE:
            bars = ["low", "critical", "smart-wear", "smart-failing", "status-loading"]
            fixture = {"storageSeeds": ["bars", *bars], "storageChildren": bars,
                       "storageParents": 1, "storageInteractions": 1, "storageBuilds": 1}
        elif importing:
            archive = paths.temp / ("moonport-snapshot-iphone-" + new_id())
            device = archive / "fixture-alex"
            file = device / "fixture-archive"
            archive.mkdir(mode=0o700)
            device.mkdir(mode=0o700)
            put(file, b"")
            identities = [{k: v for k, v in bind(p).items() if k != "path"} for p in (paths.temp, archive, device, file)]
            roles = ("importCopying importTrashFailed importExtracting importSuccess importFailed importCancelled "
                     "importWaiting importCreating importReady importAmbiguous importRequestFailed importDisconnected "
                     "importDeleted importDeleteFailed importInterrupted").split()
            fixture = {"phoneRoles": roles, "phoneBuilds": 1, "archiveRolledBack": True,
                       "archive": {"output": str(path), "root": str(archive), "file": str(file),
                                   "owners": identities, "resolverVerified": True}}
            if fault == "family-archive-inode":
                identities[-1]["inode"] += 1
            if fault != "family-archive-missing":
                peer.emit("archive", item, fixture["archive"])
                peer.reply("archive-observed", item)
            if fault == "family-archive-premature":
                file.unlink()
                device.rmdir()
                archive.rmdir()
        elif state == ORDERED_STORAGE:
            fixture = {"storageSeeds": ["smart-many-open"], "storageChildren": [],
                       "storageParents": 1, "storageInteractions": 1, "storageBuilds": 1}
        else:
            fixture = {}
        png = picture(state)
        unequal = ((state == ORDERED_RAW and fault in ("collect-unequal", "collect-dirty"))
                   or (state == ORDERED_STORAGE and fault == "collect-unequal"))
        paths.capture(png)
        paths.capture(picture(state, drift=True) if unequal else png)
        if raw is not None:
            paths.remove(raw)
        if importing and fault != "family-archive-surviving":
            file.unlink()
            device.rmdir()
            archive.rmdir()
        if unequal:
            issue = {"phase": "draw", "reason": state + ": " + READINESS_STOP}
            cleanup = {"phase": "rollback", "reason": "inert cleanup failed"} if fault == "collect-dirty" else None
            stopped_log(peer, issue, cleanup, state)
            return 1
        readiness(state)
        facts = stage_outputs(path, state, png)
        if not peer.ordered or state != ORDERED_BACKDROP:
            print(RESTORE)
        paths.validate("validate-home", root)
        sample = {"source": "proc_pid_rusage/RUSAGE_INFO_V0/ri_phys_footprint", "pid": os.getpid(),
                  "ordinal": ordinal, "status": 0, "bytes": 1234 + ordinal, "errno": None}
        print("BATTERY-WORKER-FOOTPRINT source={source} pid={pid} ordinal={ordinal} status={status} bytes={bytes} errno=-".format_map(sample))
        chain = [path.parents[i] for i in (3, 2, 1, 0)] + [path, path / "current"]
        pixels = [4, 2] if ordinal == 2 and fault == "family-initial-geometry" else [2, 2]
        sys.stdout.flush()
        ready = {"assignment": dict.fromkeys(("admitted", "entered", "prepared", "placed", "written", "restored"), state),
                 "fixture": fixture, "geometry": {"scale": 2, "pixels": pixels}, "bindings": [bind(p) for p in chain],
                 "counts": {"bodies": 3, "retiredBodies": 0, "survivors": 0, "pools": 2, "callbacks": 1},
                 "files": facts, "sample": sample, "retirementTurns": 3 if ordinal == len(states) else 0}
        if peer.ordered:
            if raw is not None and fault == "ordered-raw-inode":
                raw = dict(raw, inode=raw["inode"] + 1)
            family = {ORDERED_PHONE: "iphone", ORDERED_RAW: "battery", ORDERED_BACKDROP: "settings",
                      ORDERED_STORAGE: "storageRussian"}[state]
            ready["ordered"] = {"family": family, "raw": raw}
        peer.emit("ready", item, ready)
        peer.reply("observed", item)
        if ordinal == 1:
            first = path / "current" / (state + ".png")
            if fault in ("family-tampered", "family-withhold-tampered"):
                first.write_bytes(picture(state, drift=True))
    peer.emit("terminal", None, {"result": "complete", "first": None, "secondary": []})
    success()
    return 0


def selection_double(argv, env, fault):
    mode = env.get("MACDASH_BATTERY_WORKER")
    if argv[4:6] == ["--list-tests", "--verbose"]:
        print("MoonportTests.SerialTests/anotherTest()/Other.swift:8:2")
        if fault != "selection-no-id":
            print(ID)
        if fault == "selection-duplicate-id":
            print(ID)
        if fault == "selection-listing-69":
            return 69
        return 0
    if "WV2DoesNotExist" in argv[5]:
        return 69
    if not mode or env.get("MACDASH_SNAPSHOT_READINESS") != "candidate":
        start_log()
        print("◇ Suite SerialTests started.")
        print(f"➜ Test {TEST} skipped.")
        passed("SerialTests", "Suite")
        passed("with 1 test in 1 suite", "Test run")
        return 0 if not mode else 1
    peer = Peer(env)
    start_log(worker=True)
    peer.emit("body", None, {})
    if mode == "throw-v1":
        stopped_log(peer, {"phase": "body", "reason": "deliberate worker throw-v1"})
        return 1
    ensure(mode == "select-v1", "unknown offline mode")
    peer.emit("terminal", None, {"result": "selected", "first": None, "secondary": []})
    success()
    return 69 if fault == "selection-helper-69" else 0


def dummy_comparator(argv, fault):
    ensure(len(argv) == 6 and argv[1:3] == ["snap-compare", "--out"] and argv[4] == "--ref" and
           argv[5] == str(Path.cwd() / "Tests/Snapshots"), "unexpected actual comparator argv")
    stage = Path(argv[3])
    pngs = list((stage / "current").glob("*.png"))
    ensure(len(pngs) == 1, "dummy comparator received extra PNGs")
    state = pngs[0].stem
    if fault in COMPARATOR_INTERRUPTS:
        leader = os.getpid()
        collector = os.getppid()
        synchronized, ready = os.pipe()
        child = os.fork()
        if child == 0:
            os.close(synchronized)
            if fault == "comparator-kill":
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
            os.write(ready, b"1")
            os.close(ready)
            time.sleep(22)
            os._exit(0)
        os.close(ready)
        ensure(os.read(synchronized, 1) == b"1" and os.getpgid(child) == leader,
               "dummy comparator descendant did not start in the owned group")
        os.close(synchronized)
        put(stage / "comparison-start.json", data({"pid": leader, "descendant": child, "collector": collector,
                                                  "group": os.getpgid(0), "fault": fault}))
        print(f"inert comparator live pid={leader} descendant={child} group={os.getpgid(0)}", flush=True)
        if fault in ("comparator-cancel", "comparator-kill"):
            os.kill(collector, signal.SIGTERM)
        elif fault == "comparator-leader-first":
            return 0
        time.sleep(22)
        return 0
    control_b = stage.name == "control-2"
    worker_normal = stage.name not in [f"control-{i}" for i in range(1, 5)] and state == DARK_NORMAL
    if worker_normal and fault == "comparator-exit":
        return 3
    changed = (worker_normal and fault in ("row-drift", "both-drift")) or (control_b and fault == "control-row-drift")
    columns = "state\talpha\thole_px\tbbox_pt\tregions\tdiff_pct\tthreshold\tverdict\ttext"
    if worker_normal and fault == "bad-header":
        columns = columns.replace("hole_px", "hole")
    ordered = fault in ("ordered-approved", "ordered-raw-inode", *COLLECTION_FAULTS)
    no_ref = (state in FAMILY_ORDER or ordered) and not (Path(argv[5]) / (state + ".png")).is_file()
    row = [state, "n/a", "0", "-", "-", "-" if no_ref else "2.0000" if changed else "0.0000", "0 px",
           "NO-REF" if no_ref else "CHANGED" if changed else "same", "-"]
    if worker_normal and fault == "bad-row":
        row.pop()
    results = columns + "\n" + "\t".join(row) + "\n" + result_footer(state)
    if worker_normal and fault == "missing-lf":
        results = results[:-1]
    if worker_normal and fault == "extra-row":
        results = results.replace("# only: ", "\t".join(row) + "\n# only: ")
    (stage / "diff").mkdir()
    if changed:
        put(stage / "diff" / (state + ".png"), picture(state))
    if not (worker_normal and fault == "missing-results"):
        put(stage / "results.tsv", results.encode())
    return 0


def double(argv):
    env = dict(os.environ)
    fault = env.get("ENGINE_REHEARSAL_FAULT", "")
    if argv[0].endswith("/vbtool"):
        return dummy_comparator(argv, fault)
    ensure(argv[0] == "swiftpm-testing-helper" and argv[-18:] == EXPECTED_PINS and argv[1] == "--test-bundle-path" and
           argv[3] == "--skip-build" and argv[-20:-18] == ["--testing-library", "swift-testing"] and
           argv[2] == argv[-21], "actual helper argv or basename changed")
    if env.get("MACDASH_BATTERY_WORKER") == "draw-v1":
        ensure(len(argv) == 28 and argv[4] == "--filter" and argv[5].startswith("^") and argv[6] == "--no-parallel",
               "wrong actual worker argument count, selector or serialization")
        return dummy_worker(env, fault)
    ensure("MACDASH_FAMILY_WORKER" not in env, "family marker outside inert draw")
    if "MACDASH_SNAPSHOTS" in env:
        ensure(len(argv) == 27 and argv[4:6] == ["--filter", "SnapshotTests"] and env["MACDASH_LIVE"] == "0",
               "wrong actual singleton filter, flags or argument count")
        return dummy_control(env, fault)
    ensure("MACDASH_ENGINE_PATHS" not in env, "selection got engine paths")
    return selection_double(argv, env, fault)


def outer_guard(job, request, family_environment=None):
    immediate = Path(job["preflight"])
    fault = job["config"]["fault"]
    if family_environment is not None:
        os.environ.clear()
        os.environ.update(family_environment, MAC_LOCK_OWNER="run-" + uuid.uuid4().hex)
        if fault == "family-extra-guard" and job["task"] == "draw":
            os.environ["ENGINE_REHEARSAL_UNAPPROVED"] = "extra"
    if job["task"] == "draw":
        r = job["work"]["reservation"]
        first = r["state"] == DARK_NORMAL and r["side"] == "A"
        if first and fault == "lock-75":
            print("offline lock contention", flush=True)
            return 75
        if first and fault == "wrapper-95":
            put(immediate, b"offline immediate preflight refused\n")
            print("offline preflight refused", flush=True)
            return 95
        if first and fault == "changed-guard-log":
            put(immediate, b"changed guard log\n")
        else:
            put(immediate, b"offline immediate preflight passed\n")
        if first and fault in ("changed-selector", "changed-shared-home"):
            job = json.loads(request.read_bytes())
            if fault == "changed-selector":
                job["config"]["selector"] += "changed"
            else:
                job["config"]["environment"]["HOME"] += "-changed"
            rewrite(request, data(job))
    else:
        if fault != "missing-preflight":
            put(immediate, b"offline immediate preflight passed\n")
    print("offline lock, power and immediate preflight observed", flush=True)
    return 0


class OfflineProvider:
    def __init__(self, bindings):
        self.bindings = json.loads(data(bindings))

    def case(self, fault, mode):
        return OfflineProvider(dict(self.bindings, fault=fault, mode=mode))

    def validate(self, config):
        saved = self.bindings
        keys = ("cwd", "helper", "comparator", "bundle", "python", "doubleScript", "check", "sharedHome", "guard")
        ensure(config["offline"] is True and all(config[key] == saved[key] for key in keys),
               "offline executable or reservation differs from parent-retained authority")
        ensure(config["fault"] == saved["fault"] and
               config["environment"] == dict(saved["environment"], ENGINE_REHEARSAL_FAULT=saved["mode"]) and
               config["comparisonEnvironment"] == dict(saved["comparisonEnvironment"], ENGINE_REHEARSAL_FAULT=saved["fault"]),
               "offline fault or environment differs from parent-retained authority")
        for program in (saved[key] for key in ("helper", "comparator", "bundle", "python", "doubleScript", "check")):
            actual = Path(program).lstat()
            fact = saved["pins"][program]
            ensure(not Path(program).is_symlink() and actual.st_nlink == 1 and
                   (actual.st_dev, actual.st_ino, actual.st_size, digest(Path(program).read_bytes())) ==
                   (fact["device"], fact["inode"], fact["length"], fact["sha256"]) and config["pins"][program] == fact,
                   "offline executable bytes or identity changed: " + program)


def exec_argument_fault(config, work, task, provider, bench):
    fault = config["fault"]
    draw = task == "draw"
    actual = dict(config)
    if (fault == "selection-executable" and not draw) or (fault == "draw-executable" and draw):
        actual["helper"] = provider.bindings["sentinelHelper"]
        actual["pins"] = dict(actual["pins"], **{actual["helper"]: bench.file_fact(actual["helper"])[1]})
    if fault == "comparator-executable" and draw:
        actual["comparator"] = provider.bindings["sentinelComparator"]
        actual["pins"] = dict(actual["pins"], **{actual["comparator"]: bench.file_fact(actual["comparator"])[1]})
    if fault == "pre-exec-home" and draw:
        actual["environment"] = dict(actual["environment"], HOME=provider.bindings["alternateHome"])
    if fault == "pre-exec-selector" and draw and work["reservation"]["role"] == "worker":
        actual["selector"] = actual["selector"].replace("liveCanaryIsolatedWorker", "liveCanaryIsolatedWorkerWV2DoesNotExist")
    if fault == "comparator-witness-exit-append" and draw:
        original_append = bench.append

        def fail_witness_exit(path, row):
            if Path(path).name == "witness.jsonl" and row["kind"] == "exit" and row["data"]["role"] == "comparator":
                observations = bench.rows(Path(work["observation"]) / "journal.jsonl")
                exits = [entry for entry in observations if entry["kind"] == "exit" and entry["data"] == row["data"]]
                ensure(len(exits) == 1, "comparator exit append did not follow its external raw record")
                bench.write(Path(work["reservation"]["out"]["path"]) / "exit-append-fault.json", data(row["data"]))
                raise OSError("deliberate comparator witness exit append error")
            original_append(path, row)

        bench.append = fail_witness_exit
    return actual


def offline_inputs(base, reader, engine, families=False):
    b = engine.B
    rig = b.private_dir(base / "rig")
    for directory in ("Sources", "Tests", "Tests/MoonportTests", "Tests/Snapshots", "tools", "tools/visual"):
        b.private_dir(rig / directory)
    for name in ("Package.swift", "Sources/App.swift", "tools/visual/vbtool.swift"):
        put(rig / name, (name + "\n").encode())
    for name in ("SnapshotSupport", "SnapshotBatteryWorker", "SnapshotBatteryWorkerStage", "SnapshotBatteryWorkerOfflineTests",
                 "SnapshotBatteryWorkerBoundary", "SnapshotBatteryWorkerBoundaryTests"):
        put(rig / "Tests/MoonportTests" / (name + ".swift"), (name + "\n").encode())
    for state in (DARK_RAW, DARK_NORMAL):
        put(rig / "Tests/Snapshots" / (state + ".png"), picture(state))
    if families:
        put(rig / "Tests/Snapshots" / (FAMILY_STORAGE + ".png"), picture(FAMILY_STORAGE))
    put(rig / "Tests/Snapshots/manifest.txt", b"offline reference membership\n")
    bundle = rig / "MoonportTests"
    put(bundle, b"offline frozen test bundle marker\n")
    helper = base / "swiftpm-testing-helper"
    comparator = base / "vbtool"
    source = base / "double.c"
    python = str(Path(sys.executable).resolve())
    implementation = """#include <stdio.h>
#include <unistd.h>

int main(int argc, char *argv[]) {
    char *next[argc + 5];
    next[0] = PYTHON_PATH;
    next[1] = "-IB";
    next[2] = SCRIPT_PATH;
    next[3] = "_double";
    for (int i = 0; i < argc; ++i) next[i + 4] = argv[i];
    next[argc + 4] = NULL;
    execv(next[0], next);
    perror("execv");
    return 126;
}
"""
    macros = f"#define PYTHON_PATH {json.dumps(python)}\n#define SCRIPT_PATH {json.dumps(SCRIPT)}\n"
    put(source, (macros + implementation).encode())
    subprocess.run(["/usr/bin/cc", "-std=c99", "-Wall", "-Wextra", "-Werror", str(source), "-o", str(helper)],
                   check=True, cwd=base, timeout=30)
    put(comparator, helper.read_bytes())
    comparator.chmod(0o700)
    sentinel = b.private_dir(base / "sentinel")
    sentinel_helper = sentinel / "swiftpm-testing-helper"
    sentinel_comparator = sentinel / "vbtool"
    sentinel_source = sentinel / "sentinel.c"
    marker = sentinel / "unexpected-execution"
    put(sentinel_source, (
        "#include <stdio.h>\nint main(void) {\n"
        f"    FILE *marker = fopen({json.dumps(str(marker))}, \"wx\");\n"
        "    if (marker != NULL) fclose(marker);\n    return 125;\n}\n").encode())
    subprocess.run(["/usr/bin/cc", "-std=c99", "-Wall", "-Wextra", "-Werror", str(sentinel_source), "-o", str(sentinel_helper)],
                   check=True, cwd=base, timeout=30)
    put(sentinel_comparator, sentinel_helper.read_bytes())
    sentinel_comparator.chmod(0o700)
    platform = base / "offline-platform"
    frameworks = str(platform / "Library/Frameworks") + ":" + str(platform / "Library/PrivateFrameworks")
    libraries = str(platform / "usr/lib")
    home = b.private_dir(base / "shared-home")
    environment = {"HOME": str(home), "DYLD_FRAMEWORK_PATH": frameworks, "DYLD_LIBRARY_PATH": libraries}
    source_paths, reference_paths = engine.memberships(rig)
    inventories = {}
    for label, paths in (("source", source_paths), ("references", reference_paths)):
        listing = base / (label + ".tsv")
        put(listing, ("".join(digest((rig / p).read_bytes()) + "\t" + p + "\n" for p in sorted(paths, key=str.encode))).encode())
        inventories[label] = str(listing)
    inventory = base / "environment.tsv"
    values = ["offline-host", "offline-account", "offline-macos", "offline-xcode", "offline-swift", str(helper),
              digest(helper.read_bytes()), "swiftpm-testing-helper", "2x", "0", "0", "-", "-", "en_US", "-", frameworks,
              libraries, ",".join(value.encode().hex() for value in EXPECTED_PINS), "candidate", "0",
              "channel_tolerance=24 max_changed_pixels=0", *ENV_LINES]
    independent_fields = ("host account macos xcode swift helper helperSHA process screen reduceTransparency increaseContrast "
                          "accent scrollbars localeGlobal dateFormatGlobal frameworks libraries pins mode live rule "
                          "processLine localeLine pinLine restoreLine").split()
    put(inventory, "".join(key + "\t" + value + "\n" for key, value in zip(independent_fields, values)).encode())
    inventories["environment"] = str(inventory)
    pinned = [helper, comparator, bundle, reader, Path(python), *map(Path, inventories.values()),
              *[Path(SCRIPT).with_name(name) for name in (
                  "snapshot_engine.py", "snapshot_engine_bench.py", "snapshot_engine_reconcile.py",
                  "snapshot_engine_coordinator.py", "snapshot_engine_rehearsal.py")]]
    config = {"offline": True, "cwd": str(rig), "helper": str(helper), "bundle": str(bundle), "comparator": str(comparator),
            "python": python, "doubleScript": SCRIPT, "sharedHome": b.directory_fact(home, private=True),
            "check": str(reader), "bundleSHA": digest(bundle.read_bytes()), "inventories": inventories,
            "references": sorted(reference_paths, key=str.encode), "envLines": ENV_LINES,
            "pins": {str(path): b.file_fact(path)[1] for path in pinned}, "environment": environment,
            "comparisonEnvironment": {"HOME": str(home)}, "selection": {"mode": "fresh", "proof": None},
            "guard": {"cwd": str(base)}}
    if families:
        config["familyDiagnostic"] = True
    return config, OfflineProvider(dict(config, sentinelHelper=str(sentinel_helper), sentinelComparator=str(sentinel_comparator),
                                        marker=str(marker), alternateHome=str(b.private_dir(base / "alternate-home"))))


def rewrite(path, raw):
    path.write_bytes(raw)
    ensure(path.read_bytes() == raw, "offline derivative did not write intended bytes")


def joint_derivative(root):
    """Rewrite a disposable root consistently while leaving the original observer seal intact."""
    plan_path = root / "plan.json"
    plan = json.loads(plan_path.read_bytes())
    changed = root / "source.tsv"
    source = changed.read_bytes()
    first, rest = source.split(b"\n", 1)
    rewrite(changed, digest(b"replaced source").encode() + b"\t" + first.split(b"\t")[1] + b"\n" + rest)
    context = root / "context.tsv"
    tokens = context.read_bytes().split(b"\t")
    tokens[1] = digest(changed.read_bytes()).encode()
    rewrite(context, b"\t".join(tokens))
    plan["context"] = digest(context.read_bytes())
    rewrite(plan_path, data(plan))
    plan_sha = digest(plan_path.read_bytes())
    log = root / "control-1/swift-test.log"
    rewrite(log, log.read_bytes().replace(b"SNAPSHOT-ENV:", b"offline rewritten diagnostic\nSNAPSHOT-ENV:", 1))
    artifact = dict(bind(log, root), role="swift-test.log", length=log.stat().st_size, sha256=digest(log.read_bytes()))
    channel_path = root / "channel.jsonl"
    channel = [json.loads(line) for line in channel_path.read_bytes().splitlines()]
    raw = []
    for index, row in enumerate(channel):
        original = json.loads(base64.b64decode(row["bytes"]))
        if index == 0:
            original = plan
        else:
            original["planSHA"] = plan_sha
            if "event" in original:
                original["context"] = plan["context"]
        changed = data(original)
        row["bytes"] = base64.b64encode(changed).decode()
        raw.append(changed)
    rewrite(channel_path, b"".join(data(row) for row in channel))
    witness_path = root / "witness.jsonl"
    witness = [json.loads(line) for line in witness_path.read_bytes().splitlines()]
    for record in witness:
        kind, detail = record["kind"], record["data"]
        if kind == "reserve":
            detail["planSHA"] = plan_sha
        elif kind == "channel":
            detail["sha256"] = digest(raw[detail["record"] - 1])
        elif kind == "artifact" and detail["path"] == artifact["path"]:
            record["data"] = artifact
        elif kind == "close":
            detail["artifacts"] = [artifact if value["path"] == artifact["path"] else value for value in detail["artifacts"]]
    rewrite(witness_path, b"".join(data(row) for row in witness))


def derivative(root, fault):
    witness_path = root / "witness.jsonl"
    plan = json.loads((root / "plan.json").read_bytes())
    records = [json.loads(line) for line in witness_path.read_bytes().splitlines()]
    cases = sorted((root / "worker" / plan["run"] / plan["generation"] / "1").iterdir())
    if fault == "changed-closure":
        record = next(row for row in records if row["kind"] == "close" and row["occurrence"] == plan["items"][1]["occurrence"])
        record["data"]["artifacts"] = list(reversed(record["data"]["artifacts"]))
    elif fault == "missing-comparator":
        occurrence = plan["items"][1]["occurrence"]
        records = [row for row in records if not (row["occurrence"] == occurrence and
                   (row["kind"] == "compare" or row["kind"] in ("spawn", "exit") and row["data"]["role"] == "comparator"))]
    elif fault in ("changed-begin", "duplicate-reply", "late-reply"):
        channel_path = root / "channel.jsonl"
        channel = [json.loads(line) for line in channel_path.read_bytes().splitlines()]
        target = next(i for i, row in enumerate(channel) if row["direction"] == "to-worker" and
                      json.loads(base64.b64decode(row["bytes"])).get("reply") == "begin")
        witness = next(i for i, row in enumerate(records) if row["kind"] == "channel" and row["data"]["record"] == target + 1)
        if fault == "changed-begin":
            reply = json.loads(base64.b64decode(channel[target]["bytes"]))
            reply["pid"] += 1
            raw = data(reply)
            channel[target]["bytes"] = base64.b64encode(raw).decode()
            records[witness]["data"]["sha256"] = digest(raw)
        else:
            copied = json.loads(data(records[witness]))
            if fault == "late-reply":
                last = max(i for i, row in enumerate(records) if row["kind"] == "channel")
                records.insert(last + 1, copied)
                channel.append(channel[target])
            else:
                records.insert(witness + 1, copied)
                channel.insert(target + 1, channel[target])
            for index, row in enumerate((row for row in records if row["kind"] == "channel"), 1):
                row["data"]["record"] = index
        rewrite(channel_path, b"".join(data(row) for row in channel))
    elif fault == "missing-stage":
        target = root / "worker" / plan["run"] / plan["generation"] / "1" / plan["items"][1]["occurrence"]
        target.rename(root.parent / "missing-stage")
        return
    elif fault in ("replacement", "alternate-link", "alternate-inode", "parent-replacement"):
        original = cases[0] / "current"
        png = next(original.iterdir())
        saved = root.parent / "replaced-original"
        if fault == "parent-replacement":
            original.rename(saved)
            original.mkdir()
            put(png, (saved / png.name).read_bytes())
        else:
            png.rename(saved)
            if fault == "alternate-link":
                png.symlink_to(saved)
            elif fault == "alternate-inode":
                os.link(saved, png)
            else:
                put(png, saved.read_bytes())
        return
    for index, row in enumerate(records, 1):
        row["seq"] = index
    rewrite(witness_path, b"".join(data(row) for row in records))


def change_raw_read(journal, fault, plan):
    ordinal = 2 if fault == "later-raw-mismatch" else None
    offset = 0
    for row in journal:
        if row["kind"] != "socket-frame" or row["data"]["direction"] != "from-worker":
            continue
        raw = base64.b64decode(row["data"]["bytes"])
        event = json.loads(raw)
        if (ordinal is None and event["event"] == "body") or (
                ordinal is not None and event["event"] == "start" and
                event["item"]["occurrence"] == plan["items"][ordinal - 1]["occurrence"]):
            break
        offset += len(raw)
    else:
        raise AssertionError("original frame missing for raw read mutation")
    for row in journal:
        if row["kind"] != "socket-recv":
            continue
        chunk = base64.b64decode(row["data"]["bytes"])
        if offset < len(chunk):
            ensure(chunk[offset:offset + 1] == raw[:1] == b"{", "raw read mutation missed the intended frame start")
            row["data"]["bytes"] = base64.b64encode(chunk[:offset] + b"X" + chunk[offset + 1:]).decode()
            return
        offset -= len(chunk)
    raise AssertionError("original direct read missing for raw read mutation")


@contextlib.contextmanager
def selection_residue(engine, fault):
    original = engine.selection

    def after_failure(config, outer, provider):
        try:
            return original(config, outer, provider)
        except engine.B.Invalid as exc:
            ensure("unexpected raw helper status" in str(exc), "residual injection lacked the original selection failure")
            folder = outer / "selection/select"
            retained = outer / "retained-selection-evidence"
            if fault == "selection-failure-unsafe-extra":
                retained.mkdir(mode=0o700)
                put(retained / "outside-marker", b"out-of-tree original\n")
                (folder / "a-unsafe-extra").symlink_to(retained, target_is_directory=True)
            else:
                os.link(folder / "swift-test.log", retained)
            put(folder / "zz-evidence", b"remaining selection evidence\n")
            raise

    if fault in SELECTION_RESIDUE:
        engine.selection = after_failure
    try:
        yield
    finally:
        engine.selection = original


def hook_factory(fault, engine):
    def hook(phase, freeze, path):
        b = engine.B
        root = Path(freeze["root"])
        outer = Path(freeze["outer"])
        if phase == "before-dispatch":
            if fault == "changed-bundle":
                rewrite(Path(freeze["config"]["bundle"]), b"substituted frozen bundle\n")
            elif fault == "changed-pin":
                path = Path(freeze["config"]["inventories"]["environment"])
                rewrite(path, path.read_bytes().replace(b"offline-account", b"other-account"))
        elif phase == "before-reader":
            if fault == "joint-tamper":
                joint_derivative(root)
            elif fault in ("changed-closure", "missing-comparator", "changed-begin", "duplicate-reply", "late-reply", "missing-stage",
                           "replacement", "alternate-link", "alternate-inode", "parent-replacement"):
                derivative(root, fault)
        elif phase == "before-reconcile":
            if fault == "drop-observer":
                path = Path(freeze["observation"]) / "journal.jsonl"
                rows = path.read_bytes().splitlines(keepends=True)
                target = next(i for i, row in enumerate(rows) if json.loads(row)["kind"] == "path-receipts")
                rewrite(path, b"".join(rows[:target] + rows[target + 1:]))
            elif fault == "changed-report":
                observed = outer / "report/verify.json"
                result = json.loads(observed.read_bytes())
                result["comparisons"][0]["fileEqual"] = False
                rewrite(observed, data(result))
                readers = outer / "report/readers.json"
                index = json.loads(readers.read_bytes())
                index["readers"][0]["stdout"] = b.file_fact(observed)[1]
                rewrite(readers, data(index))
        elif phase == "before-raw-seal":
            if fault in ("observer-drop-check", "observer-forge-check", "observer-reorder-check",
                         "cut-3-outbound", "cut-3-outbound-after-witness", *RAW_MISMATCHES):
                target = Path(freeze["observation"]) / "journal.jsonl"
                journal = b.rows(target)
                if fault in RAW_MISMATCHES:
                    change_raw_read(journal, fault, b.parse(b.read(root / "plan.json")))
                elif fault in ("cut-3-outbound", "cut-3-outbound-after-witness"):
                    reply = next(row for row in reversed(journal) if row["kind"] == "socket-send-result")
                    raw = base64.b64decode(reply["data"]["bytes"])
                    index = journal.index(reply)
                    frame, witness = journal[index + 1:index + 3]
                    ensure(b.parse(raw)["reply"] == "observed" and frame["kind"] == "socket-frame" and
                           frame["data"] == {"direction": "to-worker", "bytes": reply["data"]["bytes"]} and
                           witness["kind"] == "channel" and witness["data"]["direction"] == "to-worker" and
                           witness["data"]["sha256"] == digest(raw) and
                           (witness["launch"], witness["occurrence"]) == (frame["launch"], frame["occurrence"]) ==
                           (reply["launch"], reply["occurrence"]), "outbound fault missed the observed reply boundary")
                    position = index + (2 if fault == "cut-3-outbound" else 3)
                    journal.insert(position, dict(reply, kind="socket-send-failed", data={"bytes": "ew=="}))
                else:
                    i = next(i for i, row in enumerate(journal) if row["kind"] == "path-check" and
                             row["data"]["action"] == "capture-remove" and row["data"]["step"] == "removing")
                    if fault == "observer-drop-check":
                        journal.pop(i)
                    elif fault == "observer-forge-check":
                        journal[i]["data"]["objects"][1]["stat"][2] += 1
                    else:
                        journal[i], journal[i + 1] = journal[i + 1], journal[i]
                for index, entry in enumerate(journal, 1):
                    entry["index"] = index
                rewrite(target, b"".join(data(row) for row in journal))
            elif fault == "cut-3-wrong-wrapper":
                channel = root / "channel.jsonl"
                complete, sep, tail = channel.read_bytes().rpartition(b"\n")
                ensure(tail == b'{"direction":"from-worker"', "wrong-wrapper mutation missed the identifiable incoming wrapper")
                rewrite(channel, complete + sep + b'{"direction":"to-worker"')
            elif fault in ("cut-3-witness-gap", "cut-3-no-close"):
                target = root / "witness.jsonl"
                witness = b.rows(target)
                worker = freeze["reservations"][-1]["launch"]
                if fault == "cut-3-witness-gap":
                    i = next(i for i, row in enumerate(witness) if row["launch"] == worker and row["kind"] == "artifact" and
                             row["data"]["role"] == "swift-test.log")
                else:
                    i = next(i for i, row in enumerate(witness) if row["launch"] == worker and row["kind"] == "close" and
                             row["occurrence"] is None)
                witness.pop(i)
                rewrite(target, b"".join(data(row) for row in witness))
            elif fault == "cut-3-contrary-b":
                plan = b.parse(b.read(root / "plan.json"))
                contrary = Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / plan["items"][1]["occurrence"]
                contrary.mkdir(mode=0o700)
                put(contrary / "unexpected", b"contrary B work after cut\n")
        elif phase == "before-decision-binding" and fault == "missing-item-bound":
            changed = b.parse(b.read(path))
            ensure(changed["status"] == 0 and len(changed["dispositions"]) == 3, "missing-item derivative lacks a clean decision")
            changed["dispositions"].pop()
            rewrite(path, data(changed))
        elif phase == "after-authorization-stop" and fault == "late-after-stop":
            bindings, invocation = path
            decision_file = outer / "report/decision.json"
            decision = b.parse(b.read(decision_file))
            ensure(decision["terminal"]["result"] == "stopped", "late success lacked its original stop")
            late = b.parse(base64.b64decode(next(row["data"]["bytes"] for row in reversed(decision["observations"])
                   if row["kind"] == "socket-frame" and row["data"]["direction"] == "from-worker")))
            ensure(late["event"] == "terminal" and late["data"]["result"] == "complete", "actual late complete frame missing")
            decision["terminal"] = late["data"]
            rewrite(decision_file, data(decision))
            derived = dict(bindings, decision=b.file_fact(decision_file)[1])
            engine.local("snapshot_engine_coordinator").publish(freeze, derived, invocation=invocation)
            raise AssertionError("witnessed stop allowed late publication")
        elif phase == "before-publication":
            if fault == "late-success":
                changed = json.loads(path.read_bytes())
                changed["terminal"] = {"result": "complete", "first": None, "secondary": []}
                changed["begins"] = []
                rewrite(path, data(changed))
            elif fault == "missing-item":
                changed = json.loads(path.read_bytes())
                changed["dispositions"].pop()
                rewrite(path, data(changed))
            elif fault == "cancel-before-publication":
                raise engine.Cancelled("offline cancellation before publication")
            elif fault == "swap-before-publication":
                derivative(root, "replacement")
        elif phase == "before-entry-write" and fault == "write-fail":
            (path / "original.png").mkdir()
        elif phase == "write-entry" and fault == "short-write":
            fd, content = path
            b.write(outer / "report/injected-write.json", data({"fd": fd, "length": len(content)}))
            return os.write(fd, content[:-1])
        elif phase == "before-entry-close" and fault in ("close-fail", "shared-writer-close"):
            if fault == "shared-writer-close":
                b.write(outer / "report/injected-close.json", data({"fd": path, "length": os.fstat(path).st_size}))
            os.close(path)
        elif phase == "prepared":
            ensure(not os.path.lexists(outer / "result"), "accepted result visible before atomic rename")
            manifest = json.loads((path / "manifest.json").read_bytes())
            ensure(len(manifest["entries"]) == 3, "preparation did not contain complete unpublished manifest")
            if fault == "collision":
                (outer / "result").mkdir()
                put(outer / "result/existing", b"preserved collision\n")
        elif phase == "before-report" and fault == "report-output":
            (outer / "report/report.json").mkdir()
    return hook


def selection_offline(engine):
    b = engine.B
    target = (ID + "\n").encode()
    disabled = ("◇ Test run started.\n↳ Testing Library Version: 2403\n↳ Target Platform: arm64e-apple-macos14.0\n"
                f"◇ Suite SerialTests started.\n➜ Test {TEST} skipped.\n✔ Suite SerialTests passed after 0.1 seconds.\n"
                "✔ Test run with 1 test in 1 suite passed after 0.1 seconds.\n").encode()
    start = (f"◇ Test run started.\n◇ Suite SerialTests started.\n◇ Test {TEST} started.\n").encode()
    select = start + (f"✔ Test {TEST} passed after 0.1 seconds.\n✔ Suite SerialTests passed after 0.1 seconds.\n"
                      "✔ Test run with 1 test in 1 suite passed after 0.1 seconds.\n").encode()
    throw = start + (f"✘ Test {TEST} recorded an issue at SnapshotBatteryWorker.swift:389:5: Caught error: body: deliberate worker throw-v1\n"
                     f"✘ Test {TEST} failed after 0.1 seconds with 1 issue.\n✘ Suite SerialTests failed after 0.1 seconds with 1 issue.\n"
                     "✘ Test run with 1 test in 1 suite failed after 0.1 seconds with 1 issue.\n").encode()
    checks = 0

    def test(name, call, expected=None):
        nonlocal checks
        failure = None
        try:
            call()
        except (b.Invalid, ValueError) as exc:
            failure = str(exc)
        ensure(failure is None if expected is None else failure and expected in failure,
               f"{name}: expected {expected}, observed {failure}")
        checks += 1
        print(f"EP-B selection {name}: {failure or 'accepted'}")

    test("one-full-listing", lambda: ensure(b.listing_id(b"unrelated\n" + target, 0) == ID, "listing identity"))
    for label, value in (("absent", b"unrelated\n"), ("duplicate", target + target), ("mixed", target + b"liveCanaryIsolatedWorker()\n"),
                         ("wrong-source", target.replace(b"SnapshotBatteryWorker", b"Foreign")), ("wrong-coordinate", target.replace(b":389:", b":00:"))):
        test(label, lambda value=value: b.listing_id(value, 0),
             "invalid source-qualified" if label in ("wrong-source", "wrong-coordinate") else "missing or repeated")
    test("listing-failed", lambda: b.listing_id(target, 69), "unexpected raw helper status")
    for mode in ("no-opt-in", "wrong-candidate"):
        test(mode + "-base", lambda mode=mode: b.selection_log(mode, disabled, 0))
        old = "➜".encode()
        new = "↷".encode()
        skip = f"➜ Test {TEST} skipped.\n".encode()
        variants = {"absent": disabled.replace(skip, b""), "duplicate": disabled.replace(skip, skip + skip),
                    "wrong-name": disabled.replace(TEST.encode(), b"anotherTest()"),
                    "old-marker": disabled.replace(old, new), "both-markers": disabled.replace(skip, skip + skip.replace(old, new)),
                    "prefixed": disabled.replace(skip, b"bogus " + skip), "suffixed": disabled.replace(skip, skip[:-1] + b" extra\n"),
                    "test-start": disabled.replace(b" skipped.", b" started."), "issue": disabled.replace(skip, b"issue\n"),
                    "wrong-count": disabled.replace(b"with 1 test", b"with 2 tests"), "extra-completion": disabled + b"second completion\n",
                    "truncated": disabled[:-1]}
        for label, variant in variants.items():
            expected = "incomplete" if label == "truncated" else "wrong disabled"
            test(mode + "-" + label, lambda variant=variant, mode=mode: b.selection_log(mode, variant, 0), expected)
    for mode, log, status in (("listing", target, 0), ("select", select, 0), ("nonmatch", "◇ Test run started.\n".encode(), 69), ("throw", throw, 1)):
        test(mode + "-base", lambda: b.selection_log(mode, log, status))
        for marker in ("➜", "↷"):
            name = "Unrelated()" if mode in ("listing", "nonmatch") else TEST
            altered = log + f"{marker} Test {name} skipped.\n".encode()
            test(mode + "-" + marker, lambda: b.selection_log(mode, altered, status), "unexpected skip event")
    for mode in ("listing", "select", "no-opt-in", "wrong-candidate", "nonmatch", "throw"):
        expected = {"listing": {0}, "select": {0}, "no-opt-in": {0, 1}, "wrong-candidate": {0, 1},
                    "nonmatch": {0, 1, 69}, "throw": {1, 2, 68, 70, 255}}[mode]
        for code in (-15, -1, 0, 1, 2, 68, 69, 70, 255):
            test(f"{mode}-status-{code}", lambda: b.selection_status(mode, code),
                 None if code in expected else "unexpected raw helper status")
    return checks


def shipped_report(report):
    values = report.get("errors", [])
    errors = [entry["reason"] if type(entry) is dict else str(entry) for entry in values]
    for reader in report.get("readers", []):
        filename = Path(reader["stdout"]["path"])
        try:
            parsed = json.loads(filename.read_bytes())
        except (OSError, ValueError):
            continue
        errors.extend(entry["reason"] for entry in parsed.get("errors", []))
    return errors


def verify_observed_paths(decision):
    histories = decision["observations"]
    requests = [row for row in histories if row["kind"] == "path-request"]
    checks = [row for row in histories if row["kind"] == "path-check"]
    replies = [row for row in histories if row["kind"] == "path-reply"]
    ensure(len(requests) == len(checks) == len(replies) and len({row["launch"] for row in requests}) == 5,
           "independent path histories missing")
    counts = {}
    for request, measurement, response in zip(requests, checks, replies):
        event = json.loads(base64.b64decode(request["data"]["bytes"]))
        proof = measurement["data"]
        raw_reply = base64.b64decode(response["data"]["bytes"])
        ensure(request["index"] < measurement["index"] < response["index"] and
               request["launch"] == measurement["launch"] == response["launch"] and
               request["occurrence"] == measurement["occurrence"] == response["occurrence"] and
               response["data"]["sent"] == len(raw_reply) and proof["error"] is None and
               json.loads(raw_reply) == dict({k: v for k, v in event.items() if k != "actual"}, decision="ack"),
               "independent path exchange order or response differs")
        key = (event["action"], event["step"])
        counts[key] = counts.get(key, 0) + 1
        for obj in proof["objects"]:
            if obj["kind"] == "absent":
                ensure(obj["lookup"] is obj["descriptor"] is obj["stat"] is None, "missing independent absence")
                continue
            info = obj["descriptor"]
            ensure(obj["lookup"] == info and obj["statExit"] == 0 and
                   list(map(int, base64.b64decode(obj["statOutput"]).split())) ==
                   [info[key] for key in ("length", "device", "inode")] == obj["stat"], "missing independent stat reading")
    for action, count in (("raw-create", 4), ("capture-read", 14), ("capture-body", 4),
                          ("raw-remove", 4), ("capture-remove", 18)):
        ensure(counts.get((action, "appended")) == count, "wrong observed lifetime count for " + action)
        if action.endswith("-remove"):
            ensure(counts.get((action, "removing")) == count, "wrong observed removal permission count for " + action)


def admission_checks(base, config, provider, engine):
    b = engine.B
    results = []

    def expect(label, reason, operation):
        try:
            operation()
        except (b.Invalid, OSError, ValueError) as exc:
            ensure(reason in str(exc), label + " hit the wrong gate: " + str(exc))
            results.append({"case": label, "reason": str(exc), "status": 2})
        else:
            raise AssertionError(label + " unexpectedly passed")

    for name, offline, env, reason in (
            ("direct-offline", True, {}, "offline request refused"),
            ("absent-opt-in", False, {}, "outside live opt-in"),
            ("absent-lock", False, {"MACDASH_LIVE": "1"}, "outside approved lock"),
            ("overridden-lock-state", False, {"MACDASH_LIVE": "1", "MAC_LOCK_OWNER": "offline-owner",
                                             "MAC_LOCK_DIR": str(base)}, "inherited snapshot, fixture or lock controls"),
            ("absent-approval", False, {"MACDASH_LIVE": "1", "MAC_LOCK_OWNER": "offline-owner"}, "missing-approval.json")):
        scope = b.private_dir(base / name)
        request, preflight, outcome = (scope / item for item in ("request.json", "preflight.log", "outcome.json"))
        put(preflight, b"offline immediate preflight passed\n")
        proposed = dict(config, offline=offline)
        if name == "overridden-lock-state":
            proposed["inputPath"] = str(scope / "live-inputs.json")
        if name == "absent-approval":
            approval_input = scope / "live-inputs.json"
            wanted = ("cwd helper bundle comparator check python inventories pins environment comparisonEnvironment guard selection sharedHome").split()
            raw = {key: config[key] for key in wanted}
            raw.update(version=1, bundleRoot=config["cwd"] + "/offline.xctest",
                       approval={"path": str(scope / "missing-approval.json"), "sha256": "0" * 64})
            put(approval_input, data(raw))
            proposed["inputPath"] = str(approval_input)
        raw = data({"version": 1, "config": proposed, "work": {"deadlineNS": b.deadline_now_ns() + 30_000_000_000},
                    "intent": "wv3", "task": "draw", "preflight": str(preflight), "outcome": str(outcome)})
        put(request, raw)
        driver = str(Path(SCRIPT).with_name("snapshot_engine.py"))
        proc = subprocess.run([config["python"], "-IB", driver, "_collect", str(request), digest(raw)],
                              cwd=config["guard"]["cwd"], env=env, capture_output=True, timeout=15)
        put(scope / "stdout.log", proc.stdout)
        put(scope / "stderr.log", proc.stderr)
        ensure(proc.returncode == 2 and reason in proc.stderr.decode() and not outcome.exists(),
               name + " reached the guarded process boundary: " + proc.stderr.decode())
        results.append({"case": name, "reason": proc.stderr.decode().strip(), "status": proc.returncode})

    home = b.private_dir(base / "appointment-home")
    home_config = dict(config, sharedHome=b.directory_fact(home, private=True),
                       environment=dict(config["environment"], HOME=str(home)),
                       comparisonEnvironment=dict(config["comparisonEnvironment"], HOME=str(home)))

    def inspect_home(settings, reserved=()):
        with engine.shared_home(settings, reserved, initially_empty=True):
            pass

    inspect_home(home_config)
    alias = str(home)[len("/private"):]
    expect("home-alias", "outside disposable tree", lambda: inspect_home(dict(home_config, sharedHome=dict(home_config["sharedHome"], path=alias))))
    expect("home-overlap", "overlaps", lambda: inspect_home(home_config, (str(home.parent),)))
    occupant = home / "occupied"
    put(occupant, b"ownership test\n")
    expect("home-nonempty", "already used", lambda: inspect_home(home_config))
    home.rename(base / "prior-home")
    b.private_dir(home)
    expect("home-same-path-replacement", "binding or ownership changed", lambda: inspect_home(home_config))

    guard = {"preflight": str(base / "preflight"), "deadlineNS": 90_000_000_000, "selectionDeadlineNS": 70_000_000_000}
    for command, name in (("lock", "mac_lock.py"), ("power", "power.py"), ("locked", "locked.py"), ("watchdog", "watchdog.py")):
        executable = base / name
        put(executable, b"inert pinned guard input\n")
        guard[command] = [config["python"], "-IB", str(executable)]
    put(base / "preflight", b"inert pinned preflight input\n")
    deadline = base / "bench-deadline.txt"
    future = b.deadline_now_ns() + 90_000_000_000
    seconds, fraction = divmod(future, 1_000_000_000)
    put(deadline, f"{seconds}.{fraction:09d}\n".encode())
    pinned = {str(path): b.file_fact(path)[1] for path in (base / "mac_lock.py", base / "power.py", base / "locked.py",
                                                          base / "watchdog.py", base / "preflight", deadline)}
    test_config = dict(config, guard=guard, pins=dict(config["pins"], **pinned))
    complete_guard = dict(guard, deadlineNS=future)
    engine.pinned_commands(dict(test_config, guard=complete_guard), complete_guard)
    results.append({"case": "complete-pinned-guard", "reason": None, "status": 0})
    for name in ("lock", "power", "locked", "watchdog"):
        relative = [*guard[name][:2], Path(guard[name][-1]).name]
        bad_guard = dict(complete_guard, **{name: relative})
        expect("relative-" + name, "unpinned guard argv",
               lambda: engine.pinned_commands(dict(test_config, guard=bad_guard), bad_guard))
    rewrite(deadline, b"90.000000000\n")
    test_config["pins"][str(deadline)] = b.file_fact(deadline)[1]
    b.approved_deadline(test_config, clock=lambda: 10_000_000_000)
    ensure(engine.selection_limit(dict(test_config, offline=False, deadlineNS=90_000_000_000),
                                  10_000_000_000) == 70_000_000_000, "selection enlarged the hard deadline")
    ensure(engine.selection_limit(dict(test_config, deadlineNS=500_000_000_000), 10_000_000_000) == 310_000_000_000,
           "selection lost the original 300 second cap")
    results.append({"case": "canonical-interpreter-and-selection-cap", "reason": None, "status": 0})
    linked = base / "linked-python"
    linked.symlink_to(config["python"])
    bad_guard = dict(guard, lock=[str(linked), "-IB", guard["lock"][-1]])
    expect("linked-guard-interpreter", "unpinned guard argv", lambda: engine.pinned_commands(test_config, bad_guard))
    expect("stale-deadline", "monotonic deadline expired", lambda: b.approved_deadline(test_config, clock=lambda: 90_000_000_000))
    deadline.rename(base / "original-deadline")
    expect("missing-deadline", "bench-deadline.txt", lambda: b.approved_deadline(test_config, clock=lambda: 1))
    deadline.symlink_to(base / "original-deadline")
    expect("linked-deadline", "bench-deadline.txt", lambda: b.approved_deadline(test_config, clock=lambda: 1))
    deadline.unlink()
    put(deadline, b"1767225600.000000000\n")
    expect("changed-deadline", "changed or malformed", lambda: b.approved_deadline(test_config, clock=lambda: 1))
    test_config["pins"][str(deadline)] = b.file_fact(deadline)[1]
    expect("wrong-clock-deadline", "differs from monotonic clock binding", lambda: b.approved_deadline(test_config, clock=lambda: 1))

    owner = "run-" + "a" * 32
    parent = 24601
    started = "Wed Dec 23 10:30:00 2026"
    command = "inert bound lock parent command"
    record = {"owner": owner, "pid": parent, "purpose": "SNAPSHOT-PERFORMANCE isolated Battery",
              "start": started, "since": "2026-12-23 10:30:00"}
    lock_fixture = base / "inert-holder.json"
    put(lock_fixture, json.dumps(record).encode())
    saved = json.loads(b.read(lock_fixture))
    b.check_lock_holder(saved, owner, parent, started, command, command)
    results.append({"case": "inert-current-holder", "reason": None, "status": 0})
    expect("inert-fake-owner", "owner differs", lambda: b.check_lock_holder(saved, "nonempty", parent, started, command, command))
    expect("inert-unrelated-owner", "owner differs",
           lambda: b.check_lock_holder(saved, "run-" + "b" * 32, parent, started, command, command))
    expect("inert-unrelated-parent", "parent is not", lambda: b.check_lock_holder(saved, owner, parent + 1, started, command, command))
    expect("inert-wrong-purpose", "purpose or acquisition evidence",
           lambda: b.check_lock_holder(dict(saved, purpose="unrelated"), owner, parent, started, command, command))
    expect("inert-stale-parent", "holder start differs",
           lambda: b.check_lock_holder(saved, owner, parent, "Wed Dec 23 10:30:01 2026", command, command))
    expect("inert-absent-start", "holder start differs", lambda: b.check_lock_holder(saved, owner, parent, "", command, command))
    expect("inert-parent-command", "does not match the approved lock command",
           lambda: b.check_lock_holder(saved, owner, parent, started, "unrelated executable", command))
    expect("inert-lock-provider-refused", "unapproved live lock directory override", lambda: b.require_live_lock(test_config))
    ensure(not Path(provider.bindings["marker"]).exists(), "unapproved inert sentinel ran during admission checks")
    b.write(base / "admission-report.json", data({"cases": results}))
    return len(results)


def validate_stage_parent_receipts(report, engine):
    b = engine.B
    reconcile = engine.local("snapshot_engine_reconcile")
    f = b.parse(b.read(report["proofs"]["freeze"]))
    seal = b.parse(b.read(report["proofs"]["seal"]))
    d = report["reconciliation"]
    view = reconcile.Review(f, seal, d["readers"], Path(report["proofs"]["decision"]))
    view.journal, view.accepted_events, view.terminal = d["observations"], d["events"], d["terminal"]
    view.processes = d["processes"]
    for event in view.accepted_events:
        if event["event"] == "phase":
            view.phases.setdefault(event["item"]["occurrence"], {})[event["data"]["hook"]] = event["data"]["observations"]
    r = f["reservations"][-1]
    root = Path(f["root"])
    plan = b.parse(b.read(root / "plan.json"))
    source = d["workerPaths"]
    view.receipts[r["launch"]] = source
    view.launch_paths(r, set(), set())
    verified = []
    offset = 2
    for item, count in zip(plan["items"], (10, 8, 10)):
        stage = Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / item["occurrence"]
        raw = view.phases[item["occurrence"]]["didPrepare"]["raw"]
        segment = source[offset:offset + count]
        samples = b.worker_receipts(segment, r, stage, item["state"], raw)
        ensure(len(samples) == len(set(samples)) == 2 and segment[0]["actual"]["output"] ==
               segment[-1]["actual"]["output"] == plan["out"], "worker validation or sample count differs")
        for label, index in (("first", 0), ("last", count - 1)):
            changed = json.loads(data(segment))
            changed[index]["actual"]["output"] = str(stage)
            derivative = source[:offset] + changed + source[offset + count:]
            view.receipts[r["launch"]] = derivative
            reasons = []
            for operation, error in (
                    (lambda: b.worker_receipts(changed, r, stage, item["state"], raw), b.Invalid),
                    (lambda: view.launch_paths(r, set(), set()), reconcile.Rejected)):
                try:
                    operation()
                except error as exc:
                    ensure("path validation output" in str(exc), "stage spelling hit the wrong validator: " + str(exc))
                    reasons.append(str(exc))
                else:
                    raise AssertionError("stage output spelling was accepted")
            verified.append({"case": f"stage-output-{item['ordinal']}-{label}", "ordinal": item["ordinal"],
                             "occurrence": item["occurrence"], "index": changed[index]["index"], "reasons": reasons})
        offset += count
    ensure(offset == len(source), "unexpected worker path segments")
    evidence = Path(report["outer"]) / "report/ep1-receipts.json"
    b.write(evidence, data({"cases": verified}))
    return len(verified)


def inspect_run(case, report, engine, intent):
    b = engine.B
    outer = Path(report["outer"])
    commits = report["committed"]
    destination = outer / "result"
    if case in ("diagnostic", "coordinator", "report-output", "reviewed-selection"):
        d = report["reconciliation"]
        ensure(d["status"] == 0 and d["errors"] == [] and [r["exit"] for r in report["readers"]] == [0], "clean verdict disagrees")
        ensure(len(d["comparisons"]) == 8 and all(pair["fileExit"] == pair["rowExit"] == 0 for pair in d["comparisons"]),
               "missing independent eight double comparisons")
        ensure(len(d["starts"]) == len(set(d["starts"])) == 3 and d["begins"] == d["prefix"] == d["starts"],
               "missing barriers or distinct Raw IDs")
        ensure(len(d["processes"]) == 5 and len({p["helper"]["pid"] for p in d["processes"]}) == 5,
               "missing independent actual helper PIDs")
        ensure(len([r for r in d["observations"] if r["kind"] == "compare"]) == 7 and
               len([r for r in d["observations"] if r["kind"] == "close"]) == 8,
               "missing seven comparators or eight closures")
        ensure(sum(record["action"] == "capture-read" for record in d["workerPaths"]) == 6, "missing worker path samples")
        ensure(len([e for e in d["events"] if e["event"] == "phase"]) == 52, "incorrect phase count")
        verify_observed_paths(d)
        if case != "report-output":
            first = report["readers"][0]
            second = subprocess.run(first["argv"], cwd=b.parse(b.read(report["proofs"]["freeze"]))["config"]["cwd"],
                                    env={}, capture_output=True, check=False, timeout=30)
            ensure(second.returncode == first["exit"] == 0 and second.stdout == Path(first["stdout"]["path"]).read_bytes(),
                   "same immutable evidence produced different verifier decision")
        if intent == "coordinator":
            manifest = json.loads((destination / "manifest.json").read_bytes())
            ensure(commits == 3 and [x["state"] for x in manifest["entries"]] == [DARK_RAW, DARK_NORMAL, DARK_RAW] and
                   len({e["key"]["occurrence"] for e in manifest["entries"]}) == 3, "incorrect publication entries")
            workers = [pair["left"] for pair in d["comparisons"][2::2]]
            for entry, original in zip(manifest["entries"], workers):
                ensure((destination / entry["png"]["path"]).read_bytes() == Path(original["png"]).read_bytes() and
                       (destination / entry["row"]["path"]).read_bytes() == Path(original["row"]).read_bytes(),
                       "published bytes differ from original")
        else:
            ensure(commits == 0 and not os.path.lexists(destination), "diagnostic published")
            freeze = b.parse(b.read(report["proofs"]["freeze"]))
            try:
                engine.local("snapshot_engine_coordinator").publish(freeze, {})
            except b.Invalid as exc:
                ensure("diagnostic conversion" in str(exc), "wrong reason for diagnostic conversion refusal")
            else:
                raise AssertionError("diagnostic conversion was accepted")
    else:
        ensure(commits == 0, "fault committed")
        if case == "collision":
            ensure(list(destination.iterdir()) == [destination / "existing"] and
                   (destination / "existing").read_bytes() == b"preserved collision\n", "collision replaced an existing result")
        else:
            ensure(not os.path.lexists(destination), "fault exposed new result")
    if case.startswith("cut-"):
        d = report["reconciliation"]
        cut = int(case[4])
        before_witness = case == "cut-3-outbound"
        outbound = before_witness or case == "cut-3-outbound-after-witness"
        plan = b.parse(b.read(outer / "root/plan.json"))
        ordered = [item["occurrence"] for item in plan["items"]]
        counts = (0, 0, 0, 0) if cut == 0 else ((1, 1, 0, 0) if cut < 3 else (1, 1, 1, int(not before_witness)))
        ensure(d is not None and tuple(len(d[k]) for k in ("starts", "begins", "ready", "prefix")) == counts and
               d["prefix"] == ordered[:counts[-1]] and d["terminal"] is None, "wrong last verified cut prefix or barriers")
        disposition = ("unstarted" if cut == 0 else "unresolved" if cut < 3 else "provisional")
        uncertain = outbound or case in ("cut-3-ambiguous-in", "cut-3-witness-gap", "cut-3-no-close",
                                         "cut-3-malformed-in", "cut-3-outbound-like-in", "cut-3-wrong-wrapper")
        expected = [disposition, "unresolved" if uncertain or case == "cut-3-contrary-b" else "unstarted",
                    "unresolved" if uncertain else "unstarted"]
        ensure([item["occurrence"] for item in d["dispositions"]] == ordered and
               [item["disposition"] for item in d["dispositions"]] == expected, "wrong independent cut dispositions")
        ensure(d["events"][0]["event"] == "body" and d["processes"][-1]["helper"]["status"] == "signal:15",
               "cut did not retain body and raw helper signal")
        eof = [row["data"]["partial"] for row in d["observations"] if row["kind"] == "socket-eof"]
        tail = {"cut-3-partial-in": b'{"event":', "cut-3-ambiguous-in": b"?", "cut-3-malformed-in": b"{!!",
                "cut-3-outbound-like-in": b'{"reply":"begin"', "cut-3-wrong-wrapper": b'{"event":'}.get(case, b"")
        if case == "cut-3-canonical-in":
            keys = ("attempt", "batch", "context")
            tail = data(dict((key, plan[key]) for key in keys))[:-2] + b',"data":{'
        ensure(eof == [base64.b64encode(tail).decode()] and d["permissionsProved"] is not uncertain,
               "cut EOF bytes or outbound completeness differs")
        wrapper_tail = (outer / "root/channel.jsonl").read_bytes().rpartition(b"\n")[2]
        wrapper = {"cut-3-partial-in": b'{"direction":"from-worker"', "cut-3-canonical-in": b'{"direction":"from-worker"',
                   "cut-3-wrong-wrapper": b'{"direction":"to-worker"'}.get(case, b"{" if tail else b"")
        reader = json.loads(Path(report["readers"][0]["stdout"]["path"]).read_bytes())
        reader_expected = ["provisional", "unstarted", "unstarted"] if outbound else expected
        reader_prefix = ordered[:1] if before_witness else d["prefix"]
        ensure(wrapper_tail == wrapper and reader["status"] == d["status"] == 2 and reader["prefix"] == reader_prefix and
               [stage["disposition"] for stage in reader["stages"]] == reader_expected,
               "raw fragment, channel wrapper or retained reader dispositions differ")
        ensure(any(entry["fact"] == "dispositions" for entry in d["readerDisagreements"]) == outbound,
               "reader's independent suffix discrepancy was lost or invented")
        if wrapper:
            ensure(any(row["at"] == "channel transcript" and row["reason"] == "truncated channel wrapper" for row in d["errors"]) and
                   any(row["at"] == "channel transcript" and "truncated" in row["reason"] for row in reader["errors"]),
                   "truncation did not reach both readers")
        if outbound:
            projection = next(row for row in d["errors"] if row["at"] == "channel projection")
            reason = "wrong witness socket identity or scope" if before_witness else "partial outbound permission"
            ensure(projection["reason"] == reason, "outbound fault missed its first projection gap")
            ensure(d["starts"] == d["begins"] == d["ready"] == ordered[:1] and
                   [stage["occurrence"] for stage in reader["stages"] if stage["ready"] is not None] == ordered[:1],
                   "outbound fault lost the first occurrence's ready proof")
            disagreements = [dict(mode="verify", fact="dispositions", expected=expected, reader=reader_expected)]
            if before_witness:
                disagreements.insert(0, dict(mode="verify", fact="prefix", expected=[], reader=reader_prefix))
            ensure(d["readerDisagreements"] == disagreements, "wrong outbound reader disagreements")
            ensure(report["status"] == report["readers"][0]["exit"] == 2 and reader["committed"] == d["committed"] == 0 and
                   report["publication"] == {"state": "absent", "path": None}, "outbound fault authorized publication")
        ensure(not any(row["kind"] == "compare" and row["occurrence"] is not None for row in d["observations"]),
               "comparator ran after cut worker")
    if case in RAW_MISMATCHES:
        d = report["reconciliation"]
        plan = b.parse(b.read(outer / "root/plan.json"))
        first = plan["items"][0]["occurrence"]
        later = case == "later-raw-mismatch"
        prefix = [first] if later else []
        projection = next(row for row in d["errors"] if row["at"] == "channel projection")
        reader = json.loads(Path(report["readers"][0]["stdout"]["path"]).read_bytes())
        ensure(projection["reason"] == "inbound frame bytes differ from direct reads" and
               d["starts"] == d["begins"] == d["ready"] == d["prefix"] == prefix and not d["permissionsProved"] and
               all(event["item"] is None or event["item"]["occurrence"] == first for event in d["events"]) and
               (bool(d["events"]) == later) and d["terminal"] is None and
               [item["disposition"] for item in d["dispositions"]] ==
               ["provisional" if later else "unresolved", "unresolved", "unresolved"] and
               reader["status"] == 0 and len(reader["prefix"]) == 3 and
               {"status", "prefix", "events", "terminal", "dispositions"} <= {entry["fact"] for entry in d["readerDisagreements"]},
               "raw read disagreement did not stop at the first unauthenticated transition")
    if case in COMPARATOR_OUTPUT_FAULTS:
        d = report["reconciliation"]
        ensure(len(d["starts"]) == 3 and d["starts"] == d["begins"] == d["ready"] == d["prefix"] and
               len([event for event in d["events"] if event["event"] == "phase"]) == 52 and
               [item["disposition"] for item in d["dispositions"]] == ["provisional"] * 3 and
               d["terminal"]["result"] == "complete" and d["processes"][-1]["helper"]["status"] == "0" and
               all(pair["fileExit"] == 0 for pair in d["comparisons"][2:]),
               "later comparator or stage failure erased proved worker evidence")
    if case in COMPARATOR_INTERRUPTS:
        d = report["reconciliation"]
        mark = b.parse(b.read(outer / "root/control-1/comparison-start.json"))
        processes = [row for row in d["observations"] if row["kind"] in ("spawn", "exit") and row["data"]["role"] == "comparator"]
        expected_exit = "0" if case == "comparator-leader-first" else "signal:15"
        ensure(len(report["actual"]) == 1 and [entry["kind"] for entry in processes] == ["spawn", "exit"] and
               all(entry["data"]["pid"] == mark["pid"] == mark["group"] for entry in processes) and
               mark["descendant"] != mark["pid"] and processes[1]["data"]["status"] == expected_exit and
               not b.group_members(mark["group"]), "actual comparator startup, single raw exit or group teardown unproved")
        if case == "comparator-kill":
            teardown = [row["data"] for row in d["observations"] if row["kind"] == "process-teardown" and
                        row["data"]["pid"] == mark["pid"]]
            ensure(len(teardown) == 1 and teardown[0]["signals"] == [15, 9] and not teardown[0]["groupMembers"],
                   "TERM-resistant comparator descendant did not reach KILL and proved closure")
    if case == "comparator-witness-exit-append":
        d = report["reconciliation"]
        result = report["actual"][0]["collector"]
        fact = b.parse(b.read(outer / "root/control-1/exit-append-fault.json"))
        related = [row for row in d["observations"] if row["kind"] in ("spawn", "exit") and row["data"]["pid"] == fact["pid"]]
        witness = b.rows(outer / "root/witness.jsonl")
        ensure(len(report["actual"]) == 1 and [row["kind"] for row in related] == ["spawn", "exit"] and
               related[1]["data"] == fact == {"role": "comparator", "pid": fact["pid"], "status": "0"} and
               not any(row["kind"] == "exit" and row["data"]["pid"] == fact["pid"] for row in witness) and
               result["errors"][0] == "deliberate comparator witness exit append error" and not b.group_members(fact["pid"]),
               "partial exit write was retried, obscured or left an owned process")
    if case in CAPTURE_BODY_FAULTS:
        d = report["reconciliation"]
        launch = report["actual"][0]["launch"]
        history = [row["data"] for row in d["observations"] if row["launch"] == launch and row["kind"] == "path-check"]
        receipts = d["controlPaths"][launch]
        body = next(row for row in receipts if row["action"] == "capture-body")
        read = next((row for row in receipts if row["action"] == "capture-read"), None)
        removal = [row for row in history if row["action"] == "capture-remove"]
        path = Path(body["actual"]["path"])
        swap = case == "capture-body-after-read-swap"
        ensure(len(report["actual"]) == 1 and not any(row["kind"] == "compare" for row in d["observations"]) and
               body["result"] == {"status": "error", "error": BODY_STOP} and
               BODY_STOP in (outer / "root/control-1/swift-test.log").read_text() and
               ((read is None and body["actual"]["length"] is None) if case == "capture-body-before-read" else
                (read["index"] + 1 == body["index"] and read["actual"] == body["actual"])),
               "capture body fault lacked its original read, failure or blocked comparison")
        if swap:
            retained = path.parent.with_name(path.parent.name + "-retained-original")
            ensure(len(removal) == 1 and removal[0]["step"] == "removing" and
                   "observer replaced lookup or descriptor" in removal[0]["error"] and path.is_file() and
                   retained.is_file() and path.stat().st_ino != retained.stat().st_ino == read["actual"]["inode"] and
                   not any(row["action"] == "capture-remove" for row in receipts),
                   "capture swap did not stop at the removal gate with both files retained")
        else:
            gone = next(row for row in receipts if row["action"] == "capture-remove")
            ensure(gone["index"] == body["index"] + 1 and gone["result"] == {"status": "ok", "error": None} and
                   [row["step"] for row in removal] == ["removing", "appended"] and all(row["error"] is None for row in removal) and
                   removal[0]["objects"][1]["stat"] == [gone["actual"][k] for k in ("length", "device", "inode")] and
                   [obj["kind"] for obj in removal[1]["objects"]] == ["absent", "absent"] and
                   not os.path.lexists(path) and not os.path.lexists(path.parent),
                   "capture body failure lost witnessed removal and absence")
    if case in WORKER_PATH_EOF:
        d = report["reconciliation"]
        worker = report["planned"][-1]["launch"]
        history = [row for row in d["observations"] if row["launch"] == worker]
        messages = [b.parse(base64.b64decode(row["data"]["bytes"])) for row in history if row["kind"] == "socket-frame"]
        expected = "observed" if case.endswith("-observed") else "begin"
        barrier = "ready" if expected == "observed" else "start"
        eof = next(row for row in history if row["kind"] == "path-eof")
        boundary = next(row for row in history if row["kind"] == "collection-error")
        reason = ("received premature frame before worker barrier" if case == "worker-path-eof-queued-start" else
                  "path observer closed or incomplete before worker permission")
        ensure(eof["index"] < boundary["index"] and
               boundary["data"]["reason"] == reason and
               [message.get("reply") for message in messages if "reply" in message] ==
               (["begin"] if expected == "observed" else []) and
               messages[-1]["event"] == barrier and d["pendingBarrier"]["reply"] == expected and not d["prefix"] and
               not any(row["kind"] == "compare" for row in history),
               "real worker-path EOF did not interrupt the pending W1 barrier")
        if case == "worker-path-eof-queued-start":
            chunks = b"".join(base64.b64decode(row["data"]["bytes"]) for row in history if row["kind"] == "socket-recv")
            ensure([json.loads(line)["event"] for line in chunks.splitlines()] == ["body", "start", "start"],
                   "queued W1 fault did not deliver both starts before the rejection")
    if case in ("invalid-idat-control", "invalid-idat-worker"):
        d = report["reconciliation"]
        plan = b.parse(b.read(outer / "root/plan.json"))
        if case == "invalid-idat-control":
            png = outer / "root/control-1/current" / (DARK_NORMAL + ".png")
            ensure(len(report["actual"]) == 1 and not any(row["kind"] == "compare" for row in d["observations"]),
                   "control IDAT fault admitted comparison or another launch")
        else:
            b_id = plan["items"][1]["occurrence"]
            png = Path(plan["out"]) / plan["run"] / plan["generation"] / "1" / b_id / "current" / (DARK_NORMAL + ".png")
            ids = [item["occurrence"] for item in plan["items"]]
            ensure(d["starts"] == d["begins"] == ids[:2] and d["prefix"] == ids[:1] and
                   not any(row["kind"] == "compare" and row["occurrence"] for row in d["observations"]),
                   "B IDAT fault did not withhold observed, A2 begin and worker comparisons")
        ensure(b.png_structure(b.read(png)) == (2, 2), "IDAT negative did not pass PNG structure")
    if case in ("withhold-begin", "withhold-observed"):
        pending = report["reconciliation"]["pendingBarrier"]
        ensure(pending and pending["reply"] == case.split("-")[1] and not report["reconciliation"]["prefix"],
               "withheld worker barrier did not retain the pending permission")
    if case in ("observer-inode", "observer-link", "observer-parent", "observer-length", "observer-withhold",
                "observer-reorder-reply", "observer-path-eof", "observer-worker-eof"):
        d = report["reconciliation"]
        worker = case == "observer-worker-eof"
        launch = report["planned"][-1 if worker else 0]
        history = [row for row in d["observations"] if row["launch"] == launch["launch"] and row["kind"] == "path-request"]
        last = json.loads(base64.b64decode(history[-1]["data"]["bytes"]))
        ensure(last["action"] in ("capture-read", "capture-remove") and
               os.path.lexists(last["actual"]["path"]) and not any(row["kind"] == "compare" and
               row["launch"] == launch["launch"] for row in d["observations"]) and
               len(report["actual"]) == (5 if worker else 1), "unproved transient path was removed or dependent work ran")
    if case in ("selection-executable", "draw-executable", "comparator-executable", "pre-exec-home", "pre-exec-selector", "missing-preflight"):
        if case in ("selection-executable", "missing-preflight"):
            ensure(report["actual"] == [] and report["selectionAttempts"][0]["spawn"] is None,
                   "selection ran an unapproved process")
        else:
            helper_launches = [row for row in report["reconciliation"]["observations"] if row["kind"] == "spawn" and
                               row["data"]["role"] == "helper"]
            ensure(len(helper_launches) == {"draw-executable": 0, "comparator-executable": 1,
                                            "pre-exec-home": 0, "pre-exec-selector": 4}[case] and
                   all(row["data"]["executable"] == report["pins"][row["data"]["executable"]]["path"] for row in helper_launches),
                   "substituted executable, HOME or selector reached a process")
    if case in ("short-write", "shared-writer-close"):
        operation = "write" if case == "short-write" else "close"
        injected = b.parse(b.read(outer / "report" / ("injected-" + operation + ".json")))
        ensure(injected["length"] > 0 and injected["fd"] > 2 and len(list(outer.glob("prepare-*"))) == 1,
               "writer fault did not reach the shared operation after exclusive open")
    if case.startswith("selection-") and case.endswith(("-69", "-id")):
        attempt = report["selectionAttempts"]
        raw_seal = b.parse(b.read(report["proofs"]["seal"]))
        saved = b.parse(b.read(outer / "report/report.json"))
        count = 2 if case == "selection-helper-69" else 1
        ensure(saved["selectionAttempts"] == raw_seal["selectionAttempts"] == attempt and
               [item["attempted"] for item in attempt] == ([True] * count + [False] * (6 - count)) and
               [item["exit"]["helperExit"] for item in attempt[:count]] ==
               ([0, 69] if count == 2 else [69 if case == "selection-listing-69" else 0]) and
               all(item["wrapper"]["wrapperExit"] == 0 and item["spawn"]["pid"] == item["exit"]["pid"] for item in attempt[:count]) and
               report["actual"] == [] and report["run"] is None, "early selection lost its raw guard, helper or proof status")
    if case in SELECTION_RESIDUE:
        attempt = report["selectionAttempts"]
        seal = b.parse(b.read(report["proofs"]["seal"]))
        saved = b.parse(b.read(outer / "report/report.json"))
        folder = outer / "selection/select"
        fault = folder / ("a-unsafe-extra" if case.endswith("extra") else "swift-test.log")
        sealed = {fact["path"] for fact in seal["files"]}
        ensure(saved["selectionAttempts"] == seal["selectionAttempts"] == attempt and
               saved["errors"] == seal["collectionErrors"] == report["errors"] and
               "unexpected raw helper status" in report["errors"][0]["reason"] and
               any(str(fault) in row["reason"] for row in report["errors"][1:]) and
               str(folder / "zz-evidence") in sealed and str(fault) not in sealed and
               not any(path.endswith("outside-marker") for path in sealed) and os.path.lexists(fault) and
               [slot["attempted"] for slot in attempt] == [True, True, False, False, False, False] and
               [slot["exit"]["helperExit"] for slot in attempt[:2]] == [0, 69] and
               all(slot["wrapper"]["wrapperExit"] == 0 for slot in attempt[:2]) and
               report["actual"] == [] and report["run"] is None,
               "unsafe selection residue displaced the original failure, remaining evidence or reports")
        if case.endswith("binding"):
            ensure(str(fault) in attempt[1]["missing"]["log"] and "log" not in attempt[1]["files"],
                   "selection binding fault lacked its per-file omission")
    if case in ("witnessed-stop", "dual-stop"):
        d = report["reconciliation"]
        ensure([item["disposition"] for item in d["dispositions"]] == ["stopped", "unstarted", "unstarted"] and
               len(d["begins"]) == 1 and not d["prefix"] and
               len(d["terminal"]["secondary"]) == (1 if case == "dual-stop" else 0), "witnessed stop lost prefix or secondary")
        if case == "dual-stop":
            ensure(d["terminal"]["first"]["reason"] == READINESS_STOP and d["terminal"]["secondary"][0]["reason"] == REMOVE_STOP,
                   "two-cause stop changed cause order")
    if case in ("file-drift", "row-drift", "both-drift"):
        drift = [(pair["fileEqual"], pair["rowEqual"]) for pair in report["reconciliation"]["comparisons"] if pair["ordinal"] == 2]
        expected = (case == "row-drift", case == "file-drift")
        ensure(drift == [expected, expected], "incorrect preserved file and full-row decisions")
    if case == "joint-tamper":
        ensure(report["readers"][0]["exit"] == 0 and report["reconciliation"]["status"] == 2,
               "joint internally consistent replay did not isolate independent veto")
    if case in ("lock-75", "wrapper-95", "changed-guard-log", "helper-69", "helper-signal", "helper-timeout",
                "control-failed", "missing-window-cleanup", "wrong-home-receipt", "changed-selector", "changed-shared-home"):
        ensure(len(report["actual"]) == 1, "launched another slot after the first infrastructure or control failure")
        result = report["actual"][0]
        if case in ("lock-75", "wrapper-95"):
            ensure(result["collector"] is None and result["wrapperExit"] == int(case.rsplit("-", 1)[1]),
                   "outer failure was mistaken for helper result")
        if case == "helper-69":
            ensure(result["wrapperExit"] == 0 and result["collector"]["helperExit"] == 69, "missing distinct raw helper 69")
        if case == "helper-signal":
            ensure(result["wrapperExit"] == 0 and result["collector"]["helperExit"] == -signal.SIGTERM, "raw signal was lost")
        if case in ("changed-selector", "changed-shared-home"):
            ensure(result["wrapperExit"] == 2 and result["collector"] is None and "guarded collector request differs" in
                   Path(result["wrapperLog"]).read_text(), "mutated request reached guarded dispatch")
    if case in ("changed-bundle", "changed-pin"):
        ensure(report["actual"] == [] and not any(row["kind"] == "spawn" for row in report["reconciliation"]["observations"]),
               "changed frozen input reached a helper launch")
    if case in ("control-file-drift", "control-row-drift"):
        ensure(len(report["actual"]) == 2, "launched after mismatching control pair")
        first = report["reconciliation"]["comparisons"][0]
        ensure((first["fileEqual"], first["rowEqual"]) ==
               (case == "control-row-drift", case == "control-file-drift"), "A/B gate lost independent decisions")


def rehearse_families(scratch, engine):
    b = engine.B
    b.directory_fact(scratch, private=True)
    ensure(scratch.is_absolute() and str(scratch).startswith("/private/tmp/"), "unsafe family rehearsal scratch")
    base = b.private_dir(scratch / "family-rehearsal")
    marker = base / "unused-reader"
    put(marker, b"family diagnostic does not invoke any Battery reader\n")
    config, provider = offline_inputs(b.private_dir(base / "inputs"), marker, engine, families=True)
    cases = [
        ("family-approved", 0, "", 3, None),
        ("family-stopped", 1, "", 1, 2),
        ("family-collapsed", 2, "forged complete family terminal", 1, None),
        ("family-swapped", 2, "wrong worker event identity", 1, None),
        ("family-tampered", 2, "replaced family original before comparison", 3, None),
        ("family-withhold-observed", 2, "pending family observed barrier withheld", 1, 2),
        ("family-withhold-tampered", 2, "replaced family original before comparison", 1, 2),
        ("family-withhold-cancelled", 2, "cancelled by signal 15", 1, 2),
        ("family-wrong-temp", 2, "invalid path validation evidence", 0, None),
        ("family-initial-geometry", 2, "family PNG dimensions differ from verified final sample", 1, 2),
        ("family-archive-missing", 2, "missing iPhone archive acquisition barrier", 1, 2),
        ("family-archive-inode", 2, "iPhone archive identities differ from independent witness", 1, 2),
        ("family-archive-premature", 2, "iPhone archive removed or changed before both captures", 1, 2),
        ("family-archive-surviving", 2, "owned iPhone archive file remains linked or changed", 1, 2),
        ("family-freeze-before", 2, "family freeze differs from original creation proof", 0, None),
        ("family-freeze-after", 2, "family freeze differs from original creation proof", 3, None),
        ("family-freeze-bytes", 2, "family freeze differs from original creation proof", 0, None),
        ("pre-exec-selector", 2, "family plan envelope or selector differs", 0, None),
        ("family-wrong-marker", 2, "pre-exec argv, environment or descriptors differ", 0, None),
        ("family-extra-guard", 2, "wrapper returned 2", 0, None),
    ]
    failures = []
    for name, expected, cause, acknowledged, pending in cases:
        folder = b.private_dir(base / name)
        case = dict(config, fault=name, deadlineNS=b.deadline_now_ns() + 60_000_000_000,
                    environment=dict(config["environment"], ENGINE_REHEARSAL_FAULT=name),
                    comparisonEnvironment=dict(config["comparisonEnvironment"], ENGINE_REHEARSAL_FAULT=name))

        def freeze_fault(phase, freeze, _reservation):
            path = Path(freeze["observation"]) / "freeze.json"
            if (name, phase) in (("family-freeze-before", "before-dispatch"), ("family-freeze-after", "after-draw")):
                original = path.read_bytes()
                replacement = path.with_name("freeze-replacement.json")
                put(replacement, original)
                os.replace(replacement, path)
            elif (name, phase) == ("family-freeze-bytes", "before-dispatch"):
                with path.open("r+b") as handle:
                    ensure(handle.write(b"[") == 1, "short in-place freeze substitution")

        try:
            status, report = engine.run(case, folder, b.FAMILY_INTENT, offline_hooks=freeze_fault,
                                        provider=provider.case(name, name))
            ensure(status == expected and report["committed"] == 0 and report.get("diagnosticOnly") is True
                   and report["publication"] == {"state": "absent", "path": None},
                   f"family status/disposition mismatch: {status}, {report['errors']}")
            ensure(not cause or any(cause in error for error in report["errors"]), f"family wrong failure: {report['errors']}")
            ensure([item["state"] for item in report["planned"]] == FAMILY_ORDER and len(report["prefix"]) == acknowledged
                   and [item["occurrence"] for item in report["actual"]] == report["prefix"]
                   and (report["started"] or {}).get("ordinal") == pending, "family requested order or acknowledged prefix differs")
            ensure([item["ordinal"] for item in report["unstarted"]] ==
                   list(range(acknowledged + (pending is not None) + 1, 4)), "family unstarted suffix differs")
            outer = Path(report["outer"])
            observations = b.rows(outer / "observation/journal.jsonl")
            spawned = [row["data"] for row in observations if row["kind"] == "spawn"]
            wrapper = report["wrapper"]
            ensure(all(not b.group_members(data["pid"]) for data in spawned)
                   and (wrapper is None or not b.group_members(wrapper["wrapperPID"])), "inert descendants remain")
            if name == "family-approved":
                actual = report["actual"]
                ensure(len(spawned) == 4 and len({item["output"] for item in actual}) == 3
                       and len({cap["path"] for item in actual for cap in item["captures"]}) == 6
                       and [item["reference"]["verdict"] for item in actual] == ["same", "NO-REF", "same"]
                       and all(len(item["reference"]["row"]) == 9 for item in actual)
                       and spawned[0]["environment"]["MACDASH_FAMILY_WORKER"] == "families-v1"
                       and all("MACDASH_FAMILY_WORKER" not in data["environment"] for data in spawned[1:]),
                       "closed family positive evidence differs")
                ensure(report["wrapper"]["collector"]["guardEnvironment"]["MAC_LOCK_OWNER"].startswith("run-"),
                       "missing approved guard owner")
                proof = report["proofs"]["originalFreeze"]
                seal = b.parse(b.read(report["proofs"]["seal"]))
                ensure(proof == b.file_fact(proof["path"])[1] and proof in seal["files"],
                       "original freeze absent at normal closure")
                validate = next(row["data"]["records"] for row in observations if row["kind"] == "path-receipts")[1]["actual"]
                ensure(validate["nativeTemp"].startswith("/") and validate["nativeTemp"] != validate["environmentTemp"],
                       "positive native temp did not differ from the owned parent")
                item = actual[1]
                acquired, = [row for row in observations if row["kind"] == "family-archive-acquired"]
                removed, = [row for row in observations if row["kind"] == "family-archive-removed"]
                witnesses = item["archiveWitness"]
                ensure(witnesses["acquisition"] == acquired["data"]["objects"] and witnesses["removal"] == removed["data"]["objects"]
                       and len(witnesses["acquisition"]) == 4 and len(witnesses["removal"]) == 3,
                       "missing independent archive evidence")
                for witnessed, claimed in zip(witnesses["acquisition"], item["ready"]["fixture"]["archive"]["owners"]):
                    independent = witnessed["descriptor"]
                    ensure(witnessed["lookup"] == independent and witnessed["statExit"] == 0
                           and witnessed["stat"] == [independent["length"], claimed["device"], claimed["inode"]],
                           "archive owner lacks a matching independent stat")
                ensure(all(entry["lookup"] is None for entry in witnesses["removal"])
                       and witnesses["removal"][0]["descriptor"]["links"] == 0, "archive rollback lacks independent absence")
                entries = [row for row in observations if row["occurrence"] == item["occurrence"]]
                frames = [(row["index"], json.loads(base64.b64decode(row["data"]["bytes"]))) for row in entries
                          if row["kind"] == "socket-frame"]
                barrier, = [index for index, frame in frames if frame.get("reply") == "archive-observed"]
                observed, = [index for index, frame in frames if frame.get("reply") == "observed"]
                captures = [row["index"] for row in entries if row["kind"] == "path-request"
                            and json.loads(base64.b64decode(row["data"]["bytes"]))["action"] == "capture-destination"]
                ensure(len(captures) == 2 and acquired["index"] < barrier < captures[0] < captures[1] < removed["index"] < observed,
                       "archive witness was not ordered around capture and observation")
            if name == "family-stopped":
                ensure(report["terminal"]["first"]["phase"] == "prepare"
                       and [v["phase"] for v in report["terminal"]["secondary"]] == ["rollback"]
                       and len(report["cleanupLog"]) == 1 and len(spawned) == 2
                       and report["actual"][0]["reference"]["status"] == 0, "family first and cleanup failure order differs")
            if name in ("pre-exec-selector", "family-wrong-marker", "family-extra-guard"):
                ensure(not spawned and report["wrapper"]["collector"] is None if name == "family-extra-guard"
                       else not spawned and report["wrapper"]["collector"]["pid"] is None,
                       "unauthorized family physical exec observed")
            if name == "family-extra-guard":
                ensure(b"family guard environment differs" in b.read(report["wrapper"]["wrapperLog"]),
                       "extra guard field rejected at the wrong boundary")
            if name.startswith("family-withhold-"):
                item, = report["actual"]
                ensure(any("pending family observed barrier withheld" in error for error in report["errors"]),
                       "controlled stop cause lost")
                missing = [entry for entry in report["missing"] if entry["occurrence"] == item["occurrence"]]
                if name == "family-withhold-observed":
                    originals = item["originals"]
                    closings = [row["data"]["artifacts"] for row in observations
                                if row["kind"] == "close" and row["occurrence"] == item["occurrence"]]
                    comparisons = [row["data"]["status"] for row in observations if row["kind"] == "compare"]
                    ensure([row["role"] for row in spawned] == ["helper", "comparator"]
                           and not missing and item["reference"]["status"] == 0 and len(item["reference"]["row"]) == 9
                           and comparisons == ["0"] and originals in closings
                           and {"png", "rendered.tsv", "timing.txt", "results.tsv", "compare.log"} <= {p["role"] for p in originals}
                           and all(dict(b.file_fact(outer / "root" / p["path"], empty=True, relative=outer / "root")[1],
                                        role=p["role"]) == p for p in originals), "controlled stop lost A1 comparison evidence")
                else:
                    ensure([row["role"] for row in spawned] == ["helper"] and "reference" not in item
                           and [entry["side"] for entry in missing] == ["reference"],
                           "unsafe controlled stop spawned a comparator or concealed missing evidence")
            if name.startswith("family-archive-") or name in ("family-wrong-temp", "family-initial-geometry"):
                ensure([row["role"] for row in spawned] == ["helper"], "invalid family evidence spawned another tool")
            if name.startswith("family-freeze-"):
                original = report["proofs"]["originalFreeze"]
                _, actual = b.file_fact(original["path"])
                ensure(actual != original and not Path(report["proofs"]["seal"]).exists(), "changed freeze gained an original seal")
                if name in ("family-freeze-before", "family-freeze-bytes"):
                    ensure(wrapper is None and not spawned, "changed freeze spawned a draw")
                if name == "family-freeze-bytes":
                    ensure(actual["inode"] == original["inode"] and actual["sha256"] != original["sha256"],
                           "freeze byte fault changed the inode or preserved the digest")
                else:
                    ensure(actual["inode"] != original["inode"] and actual["length"] == original["length"]
                           and actual["sha256"] == original["sha256"], "freeze identity fault did not preserve exact bytes")
            print(f"FAMILY {name} exit={status} acknowledged={acknowledged} committed=0", flush=True)
        except (AssertionError, b.Invalid, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
            failures.append((name, str(exc)))
            print(f"FAMILY {name} failed: {exc}", flush=True)
    put(base / "result.json", data({"cases": len(cases), "passed": len(cases) - len(failures), "failures": failures}))
    return 2 if failures else 0


def rehearse_ordered(catalog, schedule, scratch, engine):
    b = engine.B
    ensure(str(scratch).startswith("/private/tmp/"), "unsafe ordered rehearsal scratch")
    b.directory_fact(scratch, private=True)
    base = b.private_dir(scratch / "ordered-rehearsal")
    marker = base / "unused-reader"
    put(marker, b"ordered diagnostic does not invoke any Battery reader\n")
    legacy, provider = offline_inputs(b.private_dir(base / "inputs"), marker, engine, families=True)
    ordered = {"catalog": str(catalog), "schedule": str(schedule), "first": 1, "count": 2}
    pins = {str(path): b.file_fact(path)[1] for path in (catalog, schedule)}
    config = dict(legacy, version=2, ordered=ordered, pins=legacy["pins"] | pins)
    config["inputSHA"] = digest(data(config))
    groups, rows, catalog_sha = b.ordered_inputs(config)
    ensure(groups == [{"theme": "light", "states": ORDERED_GROUPS[0]}, {"theme": "dark", "states": ORDERED_GROUPS[1]}],
           "ordered rehearsal schedule differs")

    def reject(operation, cause):
        try:
            operation()
        except b.Invalid as exc:
            ensure(cause in str(exc), "wrong ordered rejection: " + str(exc))
        else:
            raise AssertionError("missing ordered rejection: " + cause)

    exported, indexed = b.ordered_catalog(b.read(catalog))
    for states in ([ORDERED_PHONE, ORDERED_STORAGE], [ORDERED_PHONE] * 4, ["content-unknown-light"]):
        invalid = data({"version": 1, "catalogSHA": catalog_sha, "groups": [{"theme": "light", "states": states}]})
        reject(lambda: b.ordered_schedule(invalid, exported, indexed, catalog_sha), "ordered group theme, size or state")

    changed = base / "changed-schedule.json"
    put(changed, b.read(schedule))
    changed_config = dict(config, ordered=dict(ordered, schedule=str(changed)),
                          pins=config["pins"] | {str(changed): b.file_fact(changed)[1]})
    rewrite(changed, b.read(changed) + b"\n")
    reject(lambda: b.ordered_inputs(changed_config), "changed ordered catalog or schedule pin")

    dialog = rows[b"content-iphone-dialogs-dark"][1]
    empty_phone = {"phoneRoles": [], "phoneBuilds": 1, "archive": None, "archiveRolledBack": False}
    phone_evidence = {"family": "iphone", "raw": None}
    b.ordered_family_fixture(empty_phone, phone_evidence, dialog, os.getpid())
    reject(lambda: b.ordered_family_fixture(dict(empty_phone, archive={}), phone_evidence, dialog, os.getpid()),
           "iPhone role order, build or archive rollback differs")
    wrong_seed = {"storageSeeds": ["content-620-ru"], "storageChildren": [],
                  "storageParents": 1, "storageInteractions": 1, "storageBuilds": 1}
    reject(lambda: b.ordered_family_fixture(wrong_seed, {"family": "storageRussian", "raw": None},
                                           rows[ORDERED_STORAGE.encode()][1], os.getpid()), "Storage seed")

    for name, expected, acknowledged in (("ordered-approved", 0, 5), ("ordered-raw-inode", 2, 1)):
        scratch_case = b.private_dir(base / name)
        case = dict(config, fault=name, deadlineNS=b.deadline_now_ns() + 60_000_000_000,
                    environment=dict(config["environment"], ENGINE_REHEARSAL_FAULT=name),
                    comparisonEnvironment=dict(config["comparisonEnvironment"], ENGINE_REHEARSAL_FAULT=name))
        status, report = engine.run(case, scratch_case, "family-diagnostic", provider=provider.case(name, name))
        ensure(status == expected and report["diagnosticOnly"] and report["committed"] == 0
               and report["publication"] == {"state": "absent", "path": None} and report["observed"] == acknowledged,
               f"{name} status, count or disposition mismatch: {status}, {report['errors']}")
        outer = Path(report["outer"])
        closures = report["groups"]
        ensure([closure["index"] for closure in closures] == ([1, 2] if expected == 0 else [1])
               and report["unstartedGroups"] == ([] if expected == 0 else [2]), "ordered group suffix differs")
        proof = b.parse(b.read(report["selection"]["path"]))
        ensure([case["case"] for case in proof["cases"]] == list(b.SELECTION_ORDER)
               and set(p.name for p in (outer / "selection").iterdir() if p.is_dir()) == set(b.SELECTION_ORDER),
               "ordered rehearsal selection ran outside the six probes")
        actual = []
        draw_ids, guards, workers = set(), set(), set()
        for closure in closures:
            engine.check_ordered_seal(closure)
            group = b.parse(b.read(closure["report"]["path"]))
            ensure([item["state"] for item in group["planned"]] == ORDERED_GROUPS[closure["index"] - 1]
                   and [item["occurrence"] for item in group["actual"]] == group["prefix"]
                   and group["proofs"]["selection"] == report["selection"]
                   and group["committed"] == 0 and group["publication"] == {"state": "absent", "path": None},
                   "ordered group plan, prefix or authority differs")
            observations = b.rows(Path(group["outer"]) / "observation/journal.jsonl")
            spawned = [row["data"] for row in observations if row["kind"] == "spawn"]
            helper, = [proc for proc in spawned if proc["role"] == "helper"]
            guard = group["wrapper"]["wrapperPID"]
            ensure(guard not in guards and helper["pid"] not in workers and group["run"] not in draw_ids
                   and helper["environment"]["MACDASH_FAMILY_WORKER"] == ORDERED_MARKER
                   and all(not b.group_members(proc["pid"]) for proc in spawned) and not b.group_members(guard),
                   "ordered group reused ownership or left a child")
            guards.add(guard)
            workers.add(helper["pid"])
            draw_ids.add(group["run"])
            imports = [item for item in group["actual"] if item["state"] == ORDERED_PHONE]
            acquired = [row["occurrence"] for row in observations if row["kind"] == "family-archive-acquired"]
            removed = [row["occurrence"] for row in observations if row["kind"] == "family-archive-removed"]
            ensure(acquired == removed == [item["occurrence"] for item in imports]
                   and all(len(item["archiveWitness"]["acquisition"]) == 4
                           and len(item["archiveWitness"]["removal"]) == 3 for item in imports),
                   "ordered imports were not independently acquired and removed")
            actual.extend(group["actual"])
            if expected:
                ensure(any("Raw path receipts differ from owner or cleanup" in error for error in group["errors"])
                       and group["started"]["state"] == ORDERED_RAW and
                       [item["state"] for item in group["unstarted"]] == [ORDERED_PHONE]
                       and not (outer / "group-2").exists(), "Raw rejection did not stop the ordered suffix")
        ensure([item["state"] for item in actual] == (ORDERED_GROUPS[0] + ORDERED_GROUPS[1])[:acknowledged]
               and len({item["output"] for item in actual}) == acknowledged
               and len({capture["path"] for item in actual for capture in item["captures"]}) == 2 * acknowledged
               and all(len(item["reference"]["row"]) == 9 and item["reference"]["verdict"] == "NO-REF"
                       and any(artifact["role"] == "png" for artifact in item["originals"]) for item in actual),
               "ordered originals, capture cycles or full rows differ")
        if expected == 0:
            folder = b.private_dir(base / "legacy-plan")
            work, freeze, _ = engine.prepare(legacy | {"deadlineNS": case["deadlineNS"]}, folder, "family-diagnostic",
                                             report["selection"]["path"], proof)
            root = Path(work["root"])
            reservation, = freeze["reservations"]
            _, plan = b.family_plan(root, reservation, freeze["config"])
            ensure([item["state"] for item in plan["items"]] == FAMILY_ORDER, "legacy family plan changed")
            for item, state in zip(plan["items"], (FAMILY_PHONE, FAMILY_STORAGE, FAMILY_STORAGE)):
                item["state"] = state
            altered = data(plan)
            rewrite(root / "plan.json", altered)
            reject(lambda: b.family_plan(root, dict(reservation, planSHA=digest(altered)), freeze["config"]),
                   "family plan reordered or replaced occurrence")
        print(f"ORDERED {name} exit={status} groups={len(closures)} acknowledged={acknowledged} committed=0", flush=True)

    independent = [{"theme": rows[state.encode()][0], "states": [state]} for state in COLLECTION_STATES]
    for groups in (independent + independent[:1], [dict(independent[1], states=ORDERED_GROUPS[1])]):
        invalid = data({"version": 2, "catalogSHA": catalog_sha, "groups": groups})
        reject(lambda: b.ordered_schedule(invalid, exported, indexed, catalog_sha), "distinct singleton states")
    schedule_v2 = base / "independent-schedule.json"
    put(schedule_v2, data({"version": 2, "catalogSHA": catalog_sha, "groups": independent}))
    schedule_pin = b.file_fact(schedule_v2)[1]
    cases = (
        ("collect-first", "collect-unequal", 1, 2, 1, ["failed", "captured"], [1]),
        ("collect-extended", "collect-unequal", 1, 3, 1, ["failed", "captured", "failed"], [1, 3]),
        ("collect-dirty", "collect-dirty", 1, 2, 2, ["failed", "unstarted"], []),
        ("collect-clean", "collect-clean", 2, 1, 0, ["captured"], []),
    )
    for name, fault, first, count, expected, dispositions, unequal in cases:
        case = dict(legacy, version=2, ordered=dict(ordered, schedule=str(schedule_v2), first=first, count=count),
                    pins=legacy["pins"] | {str(catalog): pins[str(catalog)], str(schedule_v2): schedule_pin},
                    fault=fault, deadlineNS=b.deadline_now_ns() + 60_000_000_000,
                    environment=dict(legacy["environment"], ENGINE_REHEARSAL_FAULT=fault),
                    comparisonEnvironment=dict(legacy["comparisonEnvironment"], ENGINE_REHEARSAL_FAULT=fault))
        case["inputSHA"] = digest(data(case))
        status, report = engine.run(case, b.private_dir(base / name), "family-diagnostic", provider=provider.case(fault, fault))
        outer = Path(report["outer"])
        saved = b.parse(b.read(outer / "report/report.json"))
        buckets = ([{"code": "unequal-samples", "indices": unequal}] if unequal else
                   [{"code": "unclassified", "indices": [1]}] if expected == 2 else [])
        ensure(status == report["status"] == expected and saved == report and report["schedule"] == schedule_pin
               and report["requested"] == {"first": first, "count": count, "draws": count}
               and report["failureGroups"] == buckets and report["observed"] == 1 - (expected == 2)
               and report["committed"] == 0 and report["publication"] == {"state": "absent", "path": None},
               f"{name} result or accounting differs: {status}, {report['errors']}")
        closures = {closure["index"]: closure for closure in report["groups"]}
        attempted = [index for index, disposition in enumerate(dispositions, first) if disposition != "unstarted"]
        ensure(list(closures) == attempted and len(report["rows"]) == count
               and report["unstartedGroups"] == [index for index in range(first, first + count) if index not in closures],
               "independent collection attempted the wrong indices")
        runs, occurrences, launches, helpers, wrappers, captures = (set() for _ in range(6))
        for index, disposition, row in zip(range(first, first + count), dispositions, report["rows"]):
            state = COLLECTION_STATES[index - 1]
            expected_row = {"index": index, "state": state, "theme": independent[index - 1]["theme"],
                            "disposition": disposition}
            if disposition == "unstarted":
                ensure(row == expected_row and not (outer / f"group-{index}").exists(), "independent suffix was dispatched")
                continue
            closure = closures[index]
            engine.check_ordered_seal(closure)
            group = b.parse(b.read(closure["report"]["path"]))
            item, = group["planned"]
            work = Path(group["outer"])
            evidence = b.rows(work / "observation/journal.jsonl")
            spawned = [entry["data"] for entry in evidence if entry["kind"] == "spawn"]
            helper, = [proc for proc in spawned if proc["role"] == "helper"]
            wrapper = group["wrapper"]
            collector = wrapper["collector"]
            occurrence, run, guard = item["occurrence"], group["run"], wrapper["wrapperPID"]
            reservation = next(entry["data"] for entry in evidence if entry["kind"] == "reservation-frozen")
            ensure(row == dict(expected_row, run=run, occurrence=occurrence, report=closure["report"])
                   and item["state"] == state and group["proofs"]["selection"] == report["selection"]
                   and group["committed"] == 0 and group["publication"] == report["publication"]
                   and all(value not in seen for value, seen in ((run, runs), (occurrence, occurrences),
                           (reservation["launch"], launches), (helper["pid"], helpers), (guard, wrappers)))
                   and all(not b.group_members(proc["pid"]) for proc in spawned) and not b.group_members(guard),
                   "independent row, worker ownership or process retirement differs")
            runs.add(run)
            occurrences.add(occurrence)
            launches.add(reservation["launch"])
            helpers.add(helper["pid"])
            wrappers.add(guard)
            if disposition == "captured":
                actual, = group["actual"]
                ensure(closure["status"] == 0 and group["prefix"] == [occurrence] and actual["occurrence"] == occurrence
                       and actual["state"] == state and len(actual["reference"]["row"]) == 9
                       and actual["reference"]["verdict"] == "NO-REF"
                       and any(artifact["role"] == "png" for artifact in actual["originals"]),
                       "independent comparison or original differs")
                sample_facts = actual["captures"]
            else:
                stopped = group["terminal"]
                diagnostic = collector["diagnostic"]
                checks = [entry["data"] for entry in evidence if entry["kind"] == "path-check"
                          and entry["occurrence"] == occurrence]
                sample_facts = [check["objects"][-1]["original"] for check in checks if check["action"] == "capture-read"]
                actions = [check["action"] for check in checks if check["step"] == "appended"]
                ensure(closure["status"] == 1 and not group["actual"] and not group["prefix"] and not group["errors"]
                       and collector["helperExit"] == 1 and wrapper["wrapperExit"] == 0
                       and group["started"] == dict(item, theme=row["theme"], prefix=[])
                       and stopped["result"] == "stopped" and stopped["first"] == {"phase": "draw", "reason": state + ": " + READINESS_STOP}
                       and actions == (["validate-home"] + (["raw-create"] if state == ORDERED_RAW else []) +
                                       ["capture-destination", "capture-read", "capture-remove"] * 2 +
                                       (["raw-remove"] if state == ORDERED_RAW else []))
                       and all(check["error"] is None for check in checks), "stopped draw evidence differs")
                for check in checks:
                    if check["action"].endswith("-remove") and check["step"] == "appended":
                        ensure(check["objects"] and all(obj["kind"] == "absent" and obj["lookup"] is None
                                                        for obj in check["objects"]), "removal was not witnessed")
                if expected == 2:
                    ensure("unequalSamples" not in diagnostic and group["cleanupLog"] and
                           [cause["phase"] for cause in stopped["secondary"]] == ["rollback"], "dirty draw was classified")
                else:
                    ensure(diagnostic["unequalSamples"] == {"elapsedNS": 3, "captures": sample_facts}
                           and not stopped["secondary"] and not group["cleanupLog"], "unequal capture proof differs")
            ensure(len(sample_facts) == 2 and len({fact["path"] for fact in sample_facts}) == 2
                   and captures.isdisjoint(fact["path"] for fact in sample_facts)
                   and all(not os.path.lexists(fact["path"]) for fact in sample_facts)
                   and (sample_facts[0]["sha256"] != sample_facts[1]["sha256"]) == (disposition == "failed"),
                   "independent evidence reused, survived or misstated sample bytes")
            captures.update(fact["path"] for fact in sample_facts)
            if name == "collect-first" and index == 1:
                segment = next(entry["data"]["records"][2:] for entry in evidence if entry["kind"] == "path-receipts")
                helper_log = b.read(work / "root/swift-test.log")
                catalog_row = rows[state.encode()][1]
                digests = {fact["path"]: fact for fact in sample_facts}
                equal = dict(digests)
                equal[sample_facts[1]["path"]] = dict(sample_facts[1], sha256=sample_facts[0]["sha256"])
                missing = list(segment)
                del missing[next(i for i, entry in enumerate(missing) if entry["action"] == "capture-remove")]
                wrong = dict(stopped, first=dict(stopped["first"], reason=stopped["first"]["reason"].replace("3 ns", "4 ns")))
                ensure(b.unequal_samples(stopped, helper_log, segment, reservation, digests, catalog_row)
                       == diagnostic["unequalSamples"], "copied stop proof differs")
                for terminal, receipts, facts in ((stopped, segment, equal), (stopped, missing, digests), (wrong, segment, digests)):
                    ensure(b.unequal_samples(terminal, helper_log, receipts, reservation, facts, catalog_row) is None,
                           "invalid copied proof allowed independent continuation")
                seal_copy = base / "collection-seal-copy.json"
                put(seal_copy, b.read(closure["seal"]["path"]))
                try:
                    copied = dict(closure, seal=b.file_fact(seal_copy)[1])
                    engine.check_ordered_seal(copied)
                    rewrite(seal_copy, b.read(seal_copy) + b"\n")
                    reject(lambda: engine.check_ordered_seal(copied), "changed ordered group report or seal")
                finally:
                    seal_copy.unlink()
        print(f"ORDERED {name} exit={status} groups={len(closures)} acknowledged={report['observed']} committed=0 evidence={outer}",
              flush=True)
    return 0


def rehearse(scratch, check, engine):
    b = engine.B
    ensure(scratch.is_absolute() and str(scratch).startswith("/private/tmp/") and check.is_absolute(), "unsafe rehearsal scratch or check")
    b.directory_fact(scratch, private=True)
    b.file_fact(check)
    base = b.private_dir(scratch / "engine-rehearsal")
    baseline_config, baseline_provider = offline_inputs(base, check, engine)
    failures = []
    try:
        selection_count = selection_offline(engine)
    except AssertionError as exc:
        selection_count = 0
        failures.append(("selection-grammar", str(exc)))
    cases = [
        ("diagnostic", "wv3", 0, ""), ("coordinator", "coordinator", 0, ""), ("reviewed-selection", "wv3", 0, ""),
        ("witnessed-stop", "wv3", 1, ""), ("dual-stop", "wv3", 1, ""),
        ("file-drift", "wv3", 1, ""), ("row-drift", "wv3", 1, ""), ("both-drift", "wv3", 1, ""),
        ("lock-75", "wv3", 2, "wrapper returned 75"), ("wrapper-95", "wv3", 2, "wrapper returned 95"),
        ("changed-guard-log", "wv3", 2, "changed offline guard log"), ("helper-69", "wv3", 2, "helper returned 69"),
        ("changed-bundle", "wv3", 2, "changed input pin"), ("changed-pin", "wv3", 2, "changed input pin"),
        ("changed-selector", "wv3", 2, "wrapper returned 2"), ("changed-shared-home", "wv3", 2, "wrapper returned 2"),
        ("helper-signal", "wv3", 2, "helper returned signal:15"), ("helper-timeout", "wv3", 2, "helper timed out"),
        ("control-failed", "wv3", 2, "helper returned 1"), ("control-file-drift", "wv3", 2, "control A/B differs"),
        ("control-row-drift", "wv3", 2, "control A/B differs"), ("wrong-home-receipt", "wv3", 2, "home API"),
        ("missing-window-cleanup", "wv3", 2, "missing-window guard failure or cleanup"),
        ("changed-capture-id", "wv3", 2, "capture identity, read or removal"),
        ("missing-body", "wv3", 2, "wrong worker event identity"), ("duplicate-body", "wv3", 2, "duplicate worker body"),
        ("wrong-pid", "wv3", 2, "wrong worker event identity"), ("wrong-generation", "wv3", 2, "wrong worker event identity"),
        ("wrong-prefix", "wv3", 2, "wrong worker event identity"), ("wrong-stage-chain", "wv3", 2, "wrong stage directory chain"),
        ("missing-phase", "wv3", 2, "missing, duplicate or unordered phase"), ("duplicate-ready", "wv3", 2, "premature frame"),
        ("early-ready", "wv3", 2, "ready before ordered cleanup"), ("no-final-observed", "wv3", 2, "premature frame"),
        ("partial-frame", "wv3", 2, "partial incoming worker frame"), ("malformed-frame", "wv3", 2, "duplicate JSON key"),
        ("missing-final", "wv3", 2, "forged complete"), ("no-terminal", "wv3", 2, "worker EOF"),
        ("late-frame", "wv3", 2, "late worker frame"), ("skipped-worker", "wv3", 2, "worker success test grammar"),
        ("cut-0", "wv3", 2, "worker EOF"), ("cut-1", "wv3", 2, "worker EOF"),
        ("cut-2", "wv3", 2, "worker EOF"), ("cut-3", "wv3", 2, "worker EOF"),
        ("extra-stage", "wv3", 2, "unexpected worker attempt membership"), ("extra-png", "wv3", 2, "extra or missing rendered paths"),
        ("old-first-raw", "wv3", 2, "ready file proof differs"), ("wrong-raw-name", "wv3", 2, "extra or missing rendered paths"),
        ("invalid-png", "wv3", 2, "PNG signature"), ("comparator-exit", "wv3", 2, "comparator returned 3"),
        ("missing-results", "wv3", 2, "results.tsv"), ("bad-header", "wv3", 2, "results.tsv header"),
        ("missing-lf", "wv3", 2, "incomplete or invalid LF"), ("bad-row", "wv3", 2, "results.tsv columns"),
        ("extra-row", "wv3", 2, "results.tsv singleton"),
        ("changed-closure", "wv3", 2, "close differs"), ("missing-comparator", "wv3", 2, "comparator spawn"),
        ("missing-stage", "wv3", 2, "changed closed evidence membership"), ("replacement", "wv3", 2, "sealed original changed"),
        ("alternate-link", "wv3", 2, "unexpected entry type or link"), ("alternate-inode", "wv3", 2, "unexpected entry type or link"),
        ("parent-replacement", "wv3", 2, "sealed original changed"),
        ("changed-begin", "wv3", 2, "permission"), ("duplicate-reply", "wv3", 2, "permission"),
        ("late-reply", "wv3", 2, "after terminal"),
        ("joint-tamper", "wv3", 2, "sealed original changed"), ("drop-observer", "wv3", 2, "missing, reordered or extra observation"),
        ("changed-report", "wv3", 2, "reader comparison differs"), ("swap-before-publication", "coordinator", 2, "original binding changed"),
        ("missing-item", "coordinator", 2, "original binding changed"), ("late-success", "coordinator", 2, "original binding changed"),
        ("cancel-before-publication", "coordinator", 2, "offline cancellation"), ("collision", "coordinator", 2, "already exists"),
        ("write-fail", "coordinator", 2, "File exists"), ("close-fail", "coordinator", 2, "Bad file descriptor"),
        ("report-output", "coordinator", 2, "report output"), ("selection-duplicate-id", "wv3", 2, "missing or repeated"),
        ("selection-no-id", "wv3", 2, "missing or repeated"), ("selection-listing-69", "wv3", 2, "unexpected raw helper status"),
        ("selection-helper-69", "wv3", 2, "unexpected raw helper status"),
    ]
    originals = len(cases)
    cases += [
        ("observer-inode", "wv3", 2, "observer replaced lookup or descriptor"),
        ("observer-link", "wv3", 2, "observer replaced lookup or descriptor"),
        ("observer-parent", "wv3", 2, "observer replaced lookup or descriptor"),
        ("observer-length", "wv3", 2, "observer capture identity or length differs"),
        ("observer-withhold", "wv3", 2, "withheld path reply with capture still present"),
        ("observer-reorder-reply", "wv3", 2, "reordered path reply rejected by peer"),
        ("observer-path-eof", "wv3", 2, "control helper returned"),
        ("observer-worker-eof", "wv3", 2, "path observer remains connected"),
        ("observer-drop-check", "wv3", 2, "incomplete independent path request"),
        ("observer-forge-check", "wv3", 2, "independent stat differs"),
        ("observer-reorder-check", "wv3", 2, "reordered independent path observer sequence"),
        ("comparator-cancel", "wv3", 2, "cancelled by signal 15"),
        ("outer-cancel", "wv3", 2, "offline outer cancellation during comparator wait"),
        ("comparator-timeout", "wv3", 2, "comparator timed out"),
        ("comparator-leader-first", "wv3", 2, "comparator leader exited before an owned descendant"),
        ("comparator-post-spawn", "wv3", 2, "deliberate post-spawn recording error"),
        ("comparator-kill", "wv3", 2, "cancelled by signal 15"),
        ("selection-executable", "wv3", 2, "pre-exec executable, role or cwd differs from authority"),
        ("draw-executable", "wv3", 2, "pre-exec executable, role or cwd differs from authority"),
        ("comparator-executable", "wv3", 2, "pre-exec executable, role or cwd differs from authority"),
        ("pre-exec-home", "wv3", 2, "pre-exec HOME differs from authority"),
        ("pre-exec-selector", "wv3", 2, "pre-exec argv, environment or descriptors differ from authority"),
        ("missing-preflight", "wv3", 2, "preflight.log"),
        ("cut-3-partial-in", "wv3", 2, "partial incoming worker frame"),
        ("cut-3-ambiguous-in", "wv3", 2, "partial incoming worker frame"),
        ("cut-3-outbound", "wv3", 2, "wrong witness socket identity or scope"),
        ("cut-3-outbound-after-witness", "wv3", 2, "partial outbound permission"),
        ("cut-3-witness-gap", "wv3", 2, "witness differs from original observer projection"),
        ("cut-3-no-close", "wv3", 2, "witness differs from original observer projection"),
        ("cut-3-contrary-b", "wv3", 2, "worker EOF"),
        ("withhold-begin", "wv3", 2, "pending worker begin barrier withheld"),
        ("withhold-observed", "wv3", 2, "pending worker observed barrier withheld"),
        ("unexpected-member", "wv3", 2, "unexpected worker attempt membership"),
        ("missing-item-bound", "coordinator", 2, "publication has omitted, reordered or duplicate occurrence"),
        ("late-after-stop", "coordinator", 2, "publication refused after irrevocable invocation stop"),
        ("short-write", "coordinator", 2, "short prepared original write"),
        ("shared-writer-close", "coordinator", 2, "Bad file descriptor"),
        ("invalid-idat-control", "wv3", 2, "invalid PNG compressed image data"),
        ("invalid-idat-worker", "wv3", 2, "invalid PNG compressed image data"),
        ("capture-body-before-read", "wv3", 2, "control helper returned 1"),
        ("capture-body-after-read", "wv3", 2, "control helper returned 1"),
        ("capture-body-after-read-swap", "wv3", 2, "observer replaced lookup or descriptor"),
        ("worker-path-eof-before-begin", "wv3", 2, "path observer closed or incomplete before worker permission"),
        ("worker-path-eof-before-observed", "wv3", 2, "path observer closed or incomplete before worker permission"),
        ("worker-path-eof-queued-start", "wv3", 2, "received premature frame before worker barrier"),
        ("comparator-witness-exit-append", "wv3", 2, "deliberate comparator witness exit append error"),
        ("cut-3-malformed-in", "wv3", 2, "partial incoming worker frame"),
        ("cut-3-outbound-like-in", "wv3", 2, "partial incoming worker frame"),
        ("cut-3-wrong-wrapper", "wv3", 2, "truncated channel wrapper"),
        ("cut-3-canonical-in", "wv3", 2, "partial incoming worker frame"),
        ("first-raw-mismatch", "wv3", 2, "inbound frame bytes differ from direct reads"),
        ("later-raw-mismatch", "wv3", 2, "inbound frame bytes differ from direct reads"),
        ("selection-failure-unsafe-extra", "wv3", 2, "unexpected raw helper status"),
        ("selection-failure-file-binding", "wv3", 2, "unexpected raw helper status"),
    ]
    passed_cases = 0
    added_cases = 0
    admission_count = 0
    validation_count = 0
    results = []
    reviewed = None
    try:
        admission_count = admission_checks(b.private_dir(base / "admission"), baseline_config, baseline_provider, engine)
    except (AssertionError, b.Invalid, OSError, ValueError, subprocess.SubprocessError) as exc:
        failures.append(("admission-checks", str(exc)))
    for position, (name, intent, expected, cause) in enumerate(cases):
        folder = b.private_dir(base / name)
        inputs, provider = baseline_config, baseline_provider
        if name in ("changed-bundle", "changed-pin"):
            inputs, provider = offline_inputs(b.private_dir(folder / "inputs"), check, engine)
        config = dict(inputs, fault=name, deadlineNS=b.deadline_now_ns() + 45_000_000_000)
        mode = "selection-helper-69" if name in SELECTION_RESIDUE else name
        config["environment"] = dict(config["environment"], ENGINE_REHEARSAL_FAULT=mode)
        config["comparisonEnvironment"] = dict(config["comparisonEnvironment"], ENGINE_REHEARSAL_FAULT=name)
        result = None
        try:
            if name == "reviewed-selection":
                ensure(reviewed is not None, "clean review input did not finish")
                config["environment"]["ENGINE_REHEARSAL_FAULT"] = "diagnostic"
                config["selection"] = {"mode": "reviewed", "proof": reviewed}
            with selection_residue(engine, name):
                status, result = engine.run(config, folder, intent, hook_factory(name, engine),
                                            provider.case(name, config["environment"]["ENGINE_REHEARSAL_FAULT"]))
            details = shipped_report(result)
            ensure(status == expected, f"expected exit {expected}, observed {status}: {details[:4]}")
            ensure(not cause or any(cause in message for message in details),
                   f"expected cause {cause!r}, observed {details[:8]}")
            inspect_run(name, result, engine, intent)
            ensure(not Path(provider.bindings["marker"]).exists(), "unapproved inert sentinel execution observed")
            if name == "diagnostic":
                reviewed = result["proofs"]["selection"]
                validation_count = validate_stage_parent_receipts(result, engine)
            first = details[0] if details else None
            results.append({"case": name, "status": status, "committed": result["committed"], "first": first,
                            "evidence": result["outer"], "processes": [slot["wrapperPID"] for slot in result["actual"]]})
            print(f"EP-B {name}: exit={status} committed={result['committed']} first={first or 'complete expected evidence'}", flush=True)
            if position < originals:
                passed_cases += 1
            else:
                added_cases += 1
        except (AssertionError, b.Invalid, OSError, ValueError, KeyError, IndexError, TypeError, StopIteration, subprocess.SubprocessError) as exc:
            failures.append((name, str(exc)))
            print(f"EP-B {name}: FAIL {exc}; evidence={result['outer'] if result else folder}", flush=True)
    print(f"EP-B {passed_cases}/{originals} original cases; {selection_count} offline selection controls; "
          f"{added_cases}/{len(cases) - originals} added process cases; {admission_count} admission and {validation_count} receipt cases", flush=True)
    b.write(base / "summary.json", b.frame({"passed": passed_cases, "planned": originals, "selectionControls": selection_count,
                                          "addedPassed": added_cases, "addedPlanned": len(cases) - originals,
                                          "admission": admission_count, "receiptDerivatives": validation_count, "cases": results,
                                          "failures": [{"case": case, "reason": error} for case, error in failures]}))
    return 0 if not failures and passed_cases == originals and added_cases == len(cases) - originals else 2


if __name__ == "__main__":
    if sys.argv[1] == "_double":
        sys.exit(double(sys.argv[2:]))
    raise SystemExit(2)

"""Explicit entry point for the isolated Battery snapshot diagnostic."""

import argparse
import base64
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import contextlib
import importlib.util
import multiprocessing
import os
from pathlib import Path
import pwd
import re
import signal
import stat
import subprocess
import sys
import time
from types import MappingProxyType


HERE = Path(__file__).resolve().parent


def local(module):
    spec = importlib.util.spec_from_file_location(module, HERE / (module + ".py"))
    loaded = importlib.util.module_from_spec(spec)
    sys.modules[module] = loaded
    spec.loader.exec_module(loaded)
    return loaded


B = local("snapshot_engine_bench")


Cancelled = B.Cancelled
POSITIVE_POWER = b"power_source=Now drawing from 'AC Power' lowpowermode=['0']"
POSITIVE_POWER_MARKERS = (
    POSITIVE_POWER,
    b"power_source=Now drawing from 'Battery Power' lowpowermode=['0']",
    b"power_source=Now drawing from 'AC Power' lowpowermode=['1']",
    b"power_source=Now drawing from 'Battery Power' lowpowermode=['1']",
)
REPORT_GUARD_ENVIRONMENT = "import json, os; print(json.dumps(dict(os.environ), sort_keys=True))"
SELECTION_LIMIT_NS = 300_000_000_000


def has_positive_power(log, *, prefix=False):
    if prefix:
        return log.startswith(POSITIVE_POWER_MARKERS)
    return any(marker in log for marker in POSITIVE_POWER_MARKERS)


def receive_signal(signum, _frame):
    B.receive_signal(signum, _frame)


def install_signals():
    for signum in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, receive_signal)


def tsv(values):
    return "".join("\t".join(row) + "\n" for row in values).encode()


def strictly_below(path, parent):
    return Path(parent) in Path(path).parents


def read_inventory(membership, path, rig, *, parallel=False, protected=None):
    data = B.read(path, empty=False)
    rows = [line.split("\t") for line in B.lines(data)]
    B.need(all(len(row) == 2 and re.fullmatch(r"[0-9a-f]{64}", row[0]) for row in rows), "malformed inventory")
    listed = [row[1] for row in rows]
    B.need(listed == sorted(set(listed), key=str.encode) and set(listed) == membership, "changed inventory membership")
    def verify(row):
        digest, relative = row
        fact = (B.digest_fact(rig / relative, empty=True) if protected is None
                else protected.file_pin(rig / relative))
        B.need(fact["sha256"] == digest, "changed inventory file " + relative)

    if parallel and protected is None:
        with ThreadPoolExecutor(max_workers=4) as executor:
            pending = deque()
            for row in rows:
                pending.append(executor.submit(verify, row))
                if len(pending) == 4:
                    pending.popleft().result()
            for result in pending:
                result.result()
    else:
        for row in rows:
            verify(row)
    return data


def walk_files(path):
    path = Path(path)
    for directory, names, files in os.walk(path, followlinks=False):
        with B.directory(directory):
            for name in sorted(names):
                B.directory_fact(Path(directory) / name)
            for name in sorted(files):
                full = Path(directory) / name
                B.need(stat.S_ISREG(full.lstat().st_mode), "non-file inventory member " + str(full))
                yield full


def memberships(rig, protected=None):
    if protected is not None:
        references = protected.files_under(rig / "Tests/Snapshots")
        sources = protected.files_under(rig / "Sources") | (protected.files_under(rig / "Tests") - references)
        sources.update(("Package.swift", "tools/visual/vbtool.swift"))
        if "Package.resolved" in protected.entries:
            sources.add("Package.resolved")
        B.need("Tests/Snapshots/manifest.txt" in references, "missing reference manifest")
        return sources, references
    sources = {str(p.relative_to(rig)) for p in walk_files(rig / "Sources")}
    references = set()
    snapshots = rig / "Tests/Snapshots"
    for path in walk_files(rig / "Tests"):
        membership = references if strictly_below(path, snapshots) else sources
        membership.add(str(path.relative_to(rig)))
    sources.update(("Package.swift", "tools/visual/vbtool.swift"))
    if os.path.lexists(rig / "Package.resolved"):
        sources.add("Package.resolved")
    B.need("Tests/Snapshots/manifest.txt" in references, "missing reference manifest")
    return sources, references


def checked_inputs(config, *, parallel_references=True, derive_references=False, lifetime=None, full=None):
    with B.protection(config, lifetime=lifetime, tree=True, full=full) as protected:
        return check_input_facts(config, protected, parallel_references, derive_references)


def check_input_facts(config, protected, parallel_references, derive_references):
    if derive_references:
        B.need("references" not in config, "initial references already supplied")
    rig = Path(config["cwd"])
    with B.directory(rig):
        pass
    for path, binding in config["pins"].items():
        actual = (protected.file_pin(path) if protected is not None and strictly_below(path, rig)
                  else B.digest_fact(path))
        B.need(actual == binding, "changed input pin " + path)
    B.need("parallelDrawing" not in config or ("ordered" in config and not config["offline"]),
           "parallel drawing outside live ordered inputs")
    if "ordered" in config:
        B.need(config["version"] == 2 and config.get("familyDiagnostic") is True and
               config["selection"] == {"mode": "fresh", "proof": None}, "ordered inputs outside fresh family authority")
        if not config["offline"]:
            B.need(B.digest_fact(config["inputPath"], empty=True)["sha256"] == config["inputSHA"]
                   and B.digest_fact(config["approval"]["path"], empty=True)["sha256"] == config["approval"]["sha256"],
                   "changed ordered input or approval")
        B.ordered_inputs(config)
    if "drawHelperRoot" in config:
        B.check_draw_helpers(config)
    lib = Path(config["bundle"])
    B.need(strictly_below(lib, rig) and config["bundleSHA"] == config["pins"][str(lib)]["sha256"],
           "unapproved bundle executable pin")
    if not config["offline"]:
        bundle_root = Path(config["bundleRoot"])
        B.need(strictly_below(bundle_root, rig) and bundle_root.suffix == ".xctest" and lib.parent == bundle_root / "Contents/MacOS",
               "unapproved test bundle location or executable")
        actual_bundle = ({str(path) for path in walk_files(bundle_root)} if protected is None
                         else {str(rig / name) for name in protected.files_under(bundle_root)})
        B.need(actual_bundle == {p for p in config["pins"] if strictly_below(p, bundle_root)}, "bundle contents differ from review")
    sources, references = memberships(rig, protected)
    source = read_inventory(sources, config["inventories"]["source"], rig, protected=protected)
    refs = read_inventory(references, config["inventories"]["references"], rig, parallel=parallel_references, protected=protected)
    env = B.read(config["inventories"]["environment"], empty=False)
    entries = [line.split("\t") for line in B.lines(env)]
    B.need(all(len(row) == 2 and all(row) for row in entries) and [row[0] for row in entries] == B.ENV_KEYS,
           "wrong frozen environment inventory")
    values = dict(entries)
    process = ("swiftpm-testing-helper" if config["offline"] or "ordered" not in config
               else B.ordered_draw_process(config))
    expected = {"helper": config["helper"], "helperSHA": config["pins"][config["helper"]]["sha256"],
                "process": process, "frameworks": config["environment"]["DYLD_FRAMEWORK_PATH"],
                "libraries": config["environment"]["DYLD_LIBRARY_PATH"], "pins": ",".join(token.encode().hex() for token in B.PINS),
                "mode": "candidate", "live": "0", "rule": "channel_tolerance=24 max_changed_pixels=0"}
    B.need(all(values[k] == v for k, v in expected.items()), "frozen environment differs from launch inputs")
    B.need(Path(config["helper"]).name == "swiftpm-testing-helper" and values["libraries"].endswith("/usr/lib"),
           "wrong direct helper or libraries")
    platform = values["libraries"][:-len("/usr/lib")]
    B.need(platform and values["frameworks"] == platform + "/Library/Frameworks:" + platform + "/Library/PrivateFrameworks",
           "wrong direct helper frameworks")
    reference_list = sorted(references, key=str.encode)
    B.need((derive_references or config.get("references") == reference_list) and config["envLines"] ==
           [values[key] for key in ("processLine", "localeLine", "pinLine", "restoreLine")],
           "reference or environment lines inconsistent")
    if not config["offline"] and "ordered" in config:
        for name, data in (("source", source), ("references", refs), ("environment", env)):
            path = config["inventories"][name]
            B.need(B.sha(data) == config["pins"][path]["sha256"], "changed input pin " + path)
    if derive_references:
        config["references"] = reference_list
    return source, refs, env


def pinned_commands(config, guard):
    programs = {"lock": "mac_lock.py", "power": "power.py", "locked": "locked.py", "watchdog": "watchdog.py"}
    python = config["python"]
    B.need(python == str(Path(sys.executable).resolve()) and python in config["pins"], "unpinned guard argv")
    B.components(python)
    B.need(B.digest_fact(python) == config["pins"][python], "changed guard argv pin")
    for command, program in programs.items():
        args = guard[command]
        B.need(type(args) is list and len(args) == 3 and all(type(value) is str and value for value in args) and
               args[1] == "-IB" and Path(args[2]).name == program, "invalid guard argv")
        script = args[2]
        B.need(args[0] == python and script.startswith("/") and script in config["pins"], "unpinned guard argv")
        B.components(script)
        B.need(B.digest_fact(script) == config["pins"][script], "changed guard argv pin")
    B.need(guard["preflight"] in config["pins"] and
           Path(guard["preflight"]) == Path(guard["locked"][-1]).with_name("preflight"), "unpinned immediate preflight")
    B.approved_deadline(config)


@contextlib.contextmanager
def shared_home(config, reserved=(), initially_empty=False):
    home = config["sharedHome"]
    B.fields(home, "path device inode")
    path = home["path"]
    B.need(type(path) is str and path.startswith("/private/tmp/"), "shared HOME outside disposable tree")
    B.components(path)
    B.need(config["environment"]["HOME"] == config["comparisonEnvironment"]["HOME"] == path,
           "shared HOME differs from approved environment")
    forbid = [config["cwd"], *config["pins"], *reserved, pwd.getpwuid(os.getuid()).pw_dir]
    if not config["offline"]:
        forbid += [config["inputPath"], config["approval"]["path"]]
    for other in forbid:
        B.need(path != other and not strictly_below(path, other) and not strictly_below(other, path),
               "shared HOME overlaps a reserved or input path")
    with B.directory(path) as fd:
        info = os.fstat(fd)
        B.need(type(home["device"]) is int and type(home["inode"]) is int and
               (info.st_dev, info.st_ino) == (home["device"], home["inode"]) and
               info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700, "shared HOME binding or ownership changed")
        if initially_empty:
            B.need(not os.listdir(fd), "shared HOME already used before draw")
        yield fd


def require_family_selection_deadline(mode, deadline_ns):
    B.need(mode == "fresh" and deadline_ns <= B.deadline_now_ns() + SELECTION_LIMIT_NS,
           "family diagnostic requires fresh selection within the approved 300-second ceiling")


def live_config(path, guarded_child=False, *, paired_child=False, lifetime=None):
    path = Path(path)
    B.need(os.environ.get("MACDASH_LIVE") == "1" and path.is_absolute(), "requires MACDASH_LIVE=1 and absolute inputs")
    B.clean_entry(True, guarded=guarded_child)
    input_bytes = B.read(path)
    raw = B.parse(input_bytes)
    version = raw.get("version")
    ordered = version == 2
    parallel = "parallelDrawing" in raw
    draw_helpers = "drawHelperRoot" in raw
    protected = "protectedComparison" in raw
    B.fields(raw, "version cwd helper bundleRoot bundle comparator check python inventories pins environment comparisonEnvironment "
             "guard selection approval sharedHome" + (" ordered" if ordered else "") + (" parallelDrawing" if parallel else "")
             + (" drawHelperRoot" if draw_helpers else "") + (" protectedComparison" if protected else ""))
    B.need(not parallel or (ordered and type(raw["parallelDrawing"]) is str and raw["parallelDrawing"] in B.DRAW_PAIRS),
           "unapproved parallel drawing mode")
    B.need(type(version) is int and version in (1, 2) and
           (raw["guard"]["cwd"] if guarded_child else raw["cwd"]) == str(Path.cwd()),
           "wrong live input version or rig cwd")
    B.fields(raw["approval"], "path sha256")
    approval = B.read(raw["approval"]["path"], empty=False)
    B.need(B.sha(approval) == raw["approval"]["sha256"], "changed independent approval")
    authority = B.parse(approval)
    B.fields(authority, "version inputSHA intents")
    B.need(authority["version"] == 1 and authority["inputSHA"] == B.sha(B.frame({k: v for k, v in raw.items() if k != "approval"}))
           and type(authority["intents"]) is list and authority["intents"] and
           (all(i in ("wv3", "coordinator") for i in authority["intents"]) or authority["intents"] == [B.FAMILY_INTENT]),
           "approval is incompatible with inputs and intent")
    B.need(not ordered or authority["intents"] == [B.FAMILY_INTENT], "ordered inputs require exclusive family intent")
    config = dict(raw, offline=False, inputPath=str(path), inputSHA=B.sha(input_bytes))
    if authority["intents"] == [B.FAMILY_INTENT]:
        B.need(not any(key.startswith(("ENGINE_REHEARSAL_", "MACDASH_")) and key != "MACDASH_LIVE"
                       for key in os.environ), "inherited controls on live family admission")
        config["familyDiagnostic"] = True
    B.fields(raw["inventories"], "source references environment")
    required = {raw[key] for key in ("helper", "bundle", "comparator", "check", "python")} | set(raw["inventories"].values())
    if draw_helpers:
        _, bundles = B.draw_helper_layout(config)
        required.update(str(path) for bundle in bundles.values() for path in B.draw_helper_files(bundle))
    required.update(str(HERE / filename) for filename in (
        "snapshot_engine.py", "snapshot_engine_bench.py", "snapshot_engine_reconcile.py", "snapshot_engine_coordinator.py",
        "SnapshotBatteryWorkerCheck.swift", "SnapshotBatteryWorkerCheckSelfTest.swift", "SnapshotBatteryWorkerCheckRegression.swift",
    ))
    B.need(required <= raw["pins"].keys(), "incomplete frozen executable, reader, driver or inventory pins")
    B.need(raw["python"] == str(Path(sys.executable).resolve()), "unapproved collector interpreter")
    B.need(all(str(Path(p)) == p and p.startswith("/") for p in raw["pins"]), "noncanonical input pin")
    B.need(all(type(env) is dict and all(type(v) is str for v in env.values()) and
               not any(k.startswith(("MACDASH_", "MAC_LOCK_", "ENGINE_REHEARSAL_", "SNAPSHOT_")) for k in env) for env in
               (raw["environment"], raw["comparisonEnvironment"])), "unapproved child environment controls")
    B.need(raw["environment"].keys() >= {"HOME", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"},
           "missing shared HOME or DYLD paths")
    B.fields(raw["guard"], "lock power locked preflight watchdog cwd day deadlineEpoch deadlineNS selectionDeadlineNS")
    with B.directory(raw["guard"]["cwd"]):
        pass
    B.need(type(raw["guard"]["deadlineNS"]) is int and type(raw["guard"]["deadlineEpoch"]) is int and
           type(raw["guard"]["selectionDeadlineNS"]) is int and time.time() < raw["guard"]["deadlineEpoch"] and
           isinstance(raw["guard"]["day"], str) and re.fullmatch(r"\d{4}-\d{2}-\d{2} \S+ [+-]\d{4}", raw["guard"]["day"]),
           "invalid day, timezone or approved hard deadline")
    pinned_commands(config, raw["guard"])
    config["deadlineNS"] = raw["guard"]["deadlineNS"]
    config["bundleSHA"] = raw["pins"][config["bundle"]]["sha256"]
    env = dict(line.split("\t", 1) for line in B.lines(B.read(raw["inventories"]["environment"])))
    config["envLines"] = [env[key] for key in ("processLine", "localeLine", "pinLine", "restoreLine")]
    B.fields(raw["selection"], "mode proof")
    B.need((raw["selection"]["mode"] == "fresh" and raw["selection"]["proof"] is None) or
           (raw["selection"]["mode"] == "reviewed" and raw["selection"]["proof"] in raw["pins"]),
           "missing reviewed selection or explicit fresh selection request")
    if config.get("familyDiagnostic"):
        require_family_selection_deadline(raw["selection"]["mode"], config["deadlineNS"])
    checked_inputs(config, parallel_references=not paired_child, derive_references=True, lifetime=lifetime,
                   full=not guarded_child)
    with shared_home(config):
        pass
    return config, authority["intents"]


def context_tsv(config, run, source_sha, refs_sha, env_sha):
    return tsv([[run, source_sha, config["bundleSHA"], config["pins"][config["comparator"]]["sha256"],
                 refs_sha, env_sha]])


def launch_context(config, run, inventories=None):
    source, refs, env = checked_inputs(config) if inventories is None else inventories
    context = context_tsv(config, run, B.sha(source), B.sha(refs), B.sha(env))
    return {"source.tsv": source, "references.tsv": refs, "environment.tsv": env, "context.tsv": context}


def selection_context(config, run):
    if config["offline"] or "ordered" not in config:
        return launch_context(config, run)["context.tsv"]
    source_sha, refs_sha, env_sha = (config["pins"][config["inventories"][name]]["sha256"]
                                     for name in ("source", "references", "environment"))
    return context_tsv(config, run, source_sha, refs_sha, env_sha)


def deadline(config, deadline_ns):
    limit = B.remaining(deadline_ns / 1_000_000_000)
    if not config["offline"]:
        wall = config["guard"]["deadlineEpoch"] - time.time()
        B.need(wall > 0, "approved wall deadline reached")
        limit = min(wall, limit)
    return limit


def family_guard_environment(config, work):
    reserved = work.get("reservation")
    home = reserved["home"]["path"] if reserved else work["home"]
    temp = reserved["temp"]["path"] if reserved else work["temp"]
    return dict(config["environment"], HOME=home, CFFIXED_USER_HOME=home, TMPDIR=temp, MACDASH_LIVE="1")


def verify_family_guard_environment(config, work, environment):
    owner = environment.get("MAC_LOCK_OWNER")
    B.need(type(owner) is str and re.fullmatch(r"run-[0-9a-f]{32}", owner) and
           environment == dict(family_guard_environment(config, work), MAC_LOCK_OWNER=owner),
           "family guard environment differs from approved parent and lock owner")


def guarded(config, job, paths, provider=None):
    preflight, wrapper, request, outcome = (paths[name] for name in ("preflight", "wrapper", "request", "outcome"))
    body = B.frame(job)
    B.write(request, body)
    command = [config["python"], "-IB", str(__file__), "_collect", str(request), B.sha(body)]
    guard = config["guard"]
    if provider is not None:
        B.need(config["offline"], "offline provider attached to live request")
        provider.validate(config)
        argv = None
        proc = multiprocessing.get_context("spawn").Process(target=offline_guarded_child,
                    args=(str(request), B.sha(body), B.parse(body), provider.bindings, str(wrapper)))
    else:
        B.need(not config["offline"], "offline collector requires parent-retained provider")
        pinned_commands(config, guard)
        argv = [*guard["lock"], "run", "--purpose", B.LOCK_PURPOSE, "--",
                *guard["power"], *guard["locked"], "child", str(preflight), *command]
        seconds = int(deadline(config, job["work"]["deadlineNS"]))
        B.need(seconds > 0, "insufficient time for guarded execution")
        argv = [*guard["watchdog"], str(seconds), *argv]
    with wrapper.open("xb", buffering=0) as log:
        with B.owned_transition():
            B.check_interruption()
            if provider is not None:
                proc.start()
            else:
                B.clean_entry(True)
                env = family_guard_environment(config, job["work"]) if config.get("familyDiagnostic") else None
                proc = subprocess.Popen(argv, cwd=guard["cwd"], stdin=subprocess.DEVNULL, stdout=log,
                                        stderr=subprocess.STDOUT, start_new_session=True, env=env)
        result = {"argv": argv, "wrapperPID": proc.pid, "wrapperExit": None, "error": None,
                  "preflight": str(preflight), "wrapperLog": str(wrapper), "collector": None}
        try:
            B.check_interruption()
            allowance = deadline(config, job["work"]["deadlineNS"])
            if provider is not None:
                if config.get("fault") == "outer-cancel" and job["task"] == "draw":
                    marker = Path(job["work"]["reservation"]["out"]["path"]) / "comparison-start.json"
                    until = B.deadline_now() + allowance
                    while not marker.exists() and proc.exitcode is None:
                        proc.join(min(0.02, B.remaining(until)))
                    observed = B.parse(B.read(marker))
                    B.need(observed["pid"] in B.group_members(observed["pid"]), "outer cancellation comparator was not live")
                    raise Cancelled("offline outer cancellation during comparator wait")
                proc.join(allowance)
                if proc.exitcode is None:
                    raise subprocess.TimeoutExpired("offline guard", allowance)
                result["wrapperExit"] = proc.exitcode
            else:
                result["wrapperExit"] = B.finish_group(proc, B.deadline_now() + allowance)
        except (Cancelled, B.Invalid, subprocess.TimeoutExpired) as exc:
            result["error"] = str(exc) or "wrapper deadline reached"
            with B.owned_transition():
                if provider is not None:
                    if proc.exitcode is None:
                        proc.terminate()
                        proc.join(4.9)
                    if proc.exitcode is None:
                        proc.kill()
                        proc.join()
                        result["error"] += "; offline guard teardown exceeded protected window"
                    result["wrapperExit"] = proc.exitcode
                else:
                    try:
                        B.stop_group(proc)
                    except (B.Invalid, OSError, subprocess.SubprocessError) as cleanup:
                        result["error"] += "; " + str(cleanup)
                    result["wrapperExit"] = proc.returncode
        if provider is not None:
            proc.close()
    if outcome.exists():
        if "sibling" in job:
            try:
                result["collector"] = B.parse(B.read(outcome))
            except (B.Invalid, OSError, ValueError) as exc:
                result["error"] = result["error"] or str(exc)
        else:
            result["collector"] = B.parse(B.read(outcome))
    if result["wrapperExit"] != 0:
        result["error"] = result["error"] or "guard or wrapper returned " + B.status(result["wrapperExit"])
    elif result["error"] is None:
        try:
            B.guard_log(preflight, config)
            if not config["offline"]:
                B.need(has_positive_power(B.read(wrapper)),
                       "unverified wrapper power approval")
            B.need(result["collector"] is not None, "guarded collector did not close")
        except (B.Invalid, OSError, ValueError) as exc:
            result["error"] = str(exc)
    return result


def job_paths(base):
    return {name: base / (name + suffix) for name, suffix in
            (("preflight", ".log"), ("wrapper", ".log"), ("request", ".json"), ("outcome", ".json"))}


def guarded_job(config, work, intent, task, folder):
    paths = job_paths(folder)
    job = {"version": 1, "config": config, "work": work, "intent": intent, "task": task,
           "preflight": str(paths["preflight"]), "outcome": str(paths["outcome"])}
    return job, paths


def execute_guarded(config, work, intent, task, folder, provider=None, sibling=None):
    checked_inputs(config)
    job, paths = guarded_job(config, work, intent, task, folder)
    sibling_job = sibling_paths = None
    if sibling is not None:
        other_config, other_work, other_folder = sibling
        checked_inputs(other_config)
        mode = config.get("parallelDrawing")
        policy = B.DRAW_PAIRS.get(mode, {}).get(config.get("groupIndex"))
        B.need(policy is not None and other_config.get("parallelDrawing") == mode
               and other_config.get("groupIndex") == policy.follower, "guarded jobs differ from the approved pair")
        sibling_job, sibling_paths = guarded_job(other_config, other_work, intent, task, other_folder)
        body = B.frame(sibling_job)
        B.write(sibling_paths["request"], body)
        job["sibling"] = {"path": str(sibling_paths["request"]), "sha256": B.sha(body)}
    result = guarded(config, job, paths, provider)
    if sibling_job is not None:
        follower_guard = sibling_paths["request"].with_name("follower-guard.json")
        follower = {"argv": None, "wrapperPID": None, "wrapperExit": None, "error": None,
                    "preflight": sibling_job["preflight"], "wrapperLog": str(sibling_paths["wrapper"]),
                    "collector": None, "sharedWrapperPID": result["wrapperPID"]}
        pair_errors = []
        for evidence, name in ((follower_guard, "guard"), (sibling_paths["outcome"], "collector")):
            try:
                if evidence.exists():
                    raw = B.parse(B.read(evidence))
                    if name == "guard":
                        follower.update(raw)
                    else:
                        follower[name] = raw
            except (B.Invalid, OSError, ValueError) as exc:
                pair_errors.append(str(exc))
        try:
            B.need(result["collector"] is not None and follower["collector"] is not None, "paired collector did not close both outcomes")
            B.need(follower.get("request") == job["sibling"] and follower["argv"] == follower_guard_argv(sibling_job)
                   and follower["cwd"] == other_config["guard"]["cwd"]
                   and follower["preflight"] == sibling_job["preflight"] and follower["wrapperLog"] == str(sibling_paths["wrapper"])
                   and follower["collector"]["guardEnvironment"] == follower["guardEnvironment"]
                   and follower["guardEnvironment"] == read_follower_guard_environment(sibling_paths["wrapper"])
                   and follower["guardEnvironment"]["MAC_LOCK_OWNER"] == result["collector"]["guardEnvironment"]["MAC_LOCK_OWNER"]
                   and (result["collector"]["collectorPID"] == follower["collector"]["collectorPID"]
                        and follower["collector"]["collectorPID"] != follower["wrapperPID"])
                   and result["collector"]["lockPID"] == follower["collector"]["lockPID"]
                   and type(follower["wrapperPID"]) is int and follower["wrapperPID"] > 1
                   and follower["wrapperExit"] == 0 and follower["error"] is None
                   and result["error"] is None, "incomplete paired guard evidence")
            B.guard_log(sibling_paths["preflight"], other_config)
            B.need(not result["collector"]["errors"] and not follower["collector"]["errors"], "paired worker did not close cleanly")
            B.require_draw_overlap(result["collector"], follower["collector"], policy=policy)
        except (B.Invalid, OSError, ValueError, KeyError, IndexError, TypeError) as exc:
            pair_errors.append(str(exc))
        for lane, selected_folder in ((result, folder), (follower, other_folder)):
            lane["pairErrors"] = pair_errors
            try:
                B.write(selected_folder / "wrapper-result.json", B.frame(lane))
            except (B.Invalid, OSError, ValueError) as exc:
                pair_errors.append(str(exc))
        return result, follower
    B.write(folder / "wrapper-result.json", B.frame(result))
    return result


def offline_guarded_child(path, expected_sha, expected_job, bindings, wrapper):
    os.setsid()
    with open(wrapper, "ab", buffering=0) as log:
        os.dup2(log.fileno(), 1)
        os.dup2(log.fileno(), 2)
    install_signals()
    rehearsal = local("snapshot_engine_rehearsal")
    try:
        provider = rehearsal.OfflineProvider(bindings)
        provider.validate(expected_job["config"])
        environment = family_guard_environment(expected_job["config"], expected_job["work"]) if expected_job["config"].get(
            "familyDiagnostic") else None
        status = rehearsal.outer_guard(expected_job, Path(path), environment)
        if status == 0:
            status = guarded_entry(path, expected_sha, (expected_job, provider))
    except (B.Invalid, OSError, ValueError, Cancelled, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr, flush=True)
        status = 2
    raise SystemExit(status)


def live_child_config(job, path, *, paired=False, follower=False, guard_environment=None, verified_freezes=None,
                      operating_deadline=None, lifetime=None):
    supplied = job["config"]
    B.need(os.environ.get("MACDASH_LIVE") == "1", "guarded child outside live opt-in")
    B.need(os.environ.get("MAC_LOCK_OWNER"), "guarded child outside approved lock")
    config, intents = live_config(supplied["inputPath"], guarded_child=True, paired_child=paired, lifetime=lifetime)
    B.require_live_lock(config, deadline=operating_deadline)
    work, task, intent = (job[key] for key in ("work", "task", "intent"))
    folder = Path(path).parent
    if not follower or guard_environment is not None:
        if config.get("familyDiagnostic"):
            environment = dict(os.environ) if not follower else guard_environment
            verify_family_guard_environment(config, work, environment)
            B.need(environment["MAC_LOCK_OWNER"] == os.environ["MAC_LOCK_OWNER"], "guard lock owner differs")
        B.need(has_positive_power(B.read(folder / "wrapper.log", empty=False)), "unverified wrapper power approval before spawn")
    if task == "draw":
        B.need(intent in intents and folder.parent.parent == Path(work["root"]).parent, "unapproved draw intent or work folder")
        raw_freeze, freeze_binding = B.file_fact(Path(work["observation"]) / "freeze.json")
        freeze = B.parse(raw_freeze)
        proof = selection_validate(freeze["selection"]["path"], config)
        config = dict(config, fullID=proof["fullID"], selector=proof["selector"])
        if "ordered" in config:
            group = folder.parent.parent
            match = re.fullmatch(r"group-([1-9][0-9]*)", group.name)
            B.need(match is not None and folder.parent == group / "guards"
                   and work["root"] == str(group / "root") and work["observation"] == str(group / "observation")
                   and freeze["outer"] == str(group)
                   and freeze["selection"]["path"] == str(group.parent / "selection/proof.json")
                   and B.digest_fact(freeze["selection"]["path"]) == freeze["selection"],
                   "ordered draw differs from original selection or group directory")
            config["groupIndex"] = int(match[1])
            B.ordered_group(config)
        pairs = B.DRAW_PAIRS.get(config.get("parallelDrawing"), {})
        index = config.get("groupIndex")
        mapped = index in pairs or any(index == policy.follower for policy in pairs.values())
        B.need(mapped == paired, "paired draw requires both approved requests")
        plan = B.read(Path(freeze["root"]) / "plan.json")
        reservation = work["reservation"]
        B.need(freeze["config"] == config and freeze["intent"] == intent and reservation in freeze["reservations"] and
               reservation["planSHA"] == freeze["planSHA"] == B.sha(plan) and folder.name == reservation["launch"] and
               work == {"root": freeze["root"], "observation": freeze["observation"], "run": freeze["run"],
                        "deadlineNS": config["deadlineNS"], "reservation": reservation}, "draw request differs from frozen authority")
        if intent == B.FAMILY_INTENT:
            B.need(freeze["reservations"] == [reservation], "family diagnostic reservation set differs")
            B.family_plan(Path(work["root"]), reservation, config)
        if verified_freezes is not None:
            verified_freezes.append((raw_freeze, freeze_binding))
    else:
        B.need(not paired and intent == "selection" and task in B.SELECTION_ORDER and config["selection"]["mode"] == "fresh" and
               folder.name == task and folder.parent.name == "selection" and str(folder) == work["root"] and
               work["home"] == str(folder / "home") and work["temp"] == str(folder / "tmp") and
               work["deadlineNS"] <= min(config["guard"]["selectionDeadlineNS"], config["deadlineNS"],
                                         B.deadline_now_ns() + SELECTION_LIMIT_NS) and
               B.read(folder / "context.tsv") == selection_context(config, work["run"]) and
               work["context"] == B.digest_fact(folder / "context.tsv", empty=True)["sha256"],
               "selection request differs from frozen authority")
        if task != "listing":
            identity = B.parse(B.read(folder.parent / "listing-identity.json"))
            listing = folder.parent / "listing/swift-test.log"
            observed = B.listing_id(B.read(listing), 0)
            B.need(identity["listing"] == B.digest_fact(listing) and identity["fullID"] == observed and
                   identity["selector"] == B.selector(observed) and identity["candidate"] == candidate_binding(config),
                   "selection request lacks original listing authority")
            config = dict(config, fullID=observed, selector=identity["selector"])
    B.need(supplied == config, "guarded child config differs from approved inputs")
    return config


def read_guarded_job(path, expected_sha, *, allow_sibling=False):
    request = B.read(path)
    B.need(B.sha(request) == expected_sha, "guarded collector request differs from reservation")
    job = B.parse(request)
    keys = "version config work intent task preflight outcome"
    B.fields(job, keys + (" sibling" if allow_sibling and "sibling" in job else ""))
    B.need(job["version"] == 1 and Path(path).name == "request.json" and
           job["preflight"] == str(Path(path).with_name("preflight.log")) and
           job["outcome"] == str(Path(path).with_name("outcome.json")), "wrong guarded request")
    return job


def follower_guard_argv(job):
    config = job["config"]
    guard = config["guard"]
    return [*guard["power"], *guard["locked"], "child", job["preflight"], config["python"], "-IB", "-c",
            REPORT_GUARD_ENVIRONMENT]


def read_follower_guard_environment(wrapper):
    log = B.read(wrapper, empty=False)
    B.need(has_positive_power(log, prefix=True) and log.endswith(b"\n"), "unverified follower guard power approval")
    _, newline, raw_environment = log[:-1].rpartition(b"\n")
    B.need(newline, "missing actual follower guard environment")
    return B.parse(raw_environment + b"\n")


def run_follower_guard(job, binding, journal, operating_deadline, cutoff):
    config, work = job["config"], job["work"]
    limit = min(operating_deadline, B.paired_cutoff(config) - B.PAIRED_TEARDOWN_SECONDS)
    B.remaining(limit)
    guarded_config = live_child_config(job, binding["path"], paired=True, follower=True, operating_deadline=limit)
    B.need(read_guarded_job(binding["path"], binding["sha256"]) == job, "changed follower request before guard")
    guard = guarded_config["guard"]
    owner = os.environ["MAC_LOCK_OWNER"]
    argv = follower_guard_argv(job)
    environment = dict(family_guard_environment(config, work), MAC_LOCK_OWNER=owner)
    wrapper = Path(binding["path"]).with_name("wrapper.log")
    evidence = {"argv": argv, "wrapperPID": None, "wrapperExit": None, "error": None, "cwd": guard["cwd"],
                "request": binding, "preflight": job["preflight"], "wrapperLog": str(wrapper), "guardEnvironment": None}
    proc = None
    try:
        with wrapper.open("xb", buffering=0) as log:
            with B.owned_transition():
                B.check_interruption()
                B.remaining(limit)
                proc = subprocess.Popen(argv, cwd=guard["cwd"], env=environment, start_new_session=True,
                                        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
                evidence["wrapperPID"] = proc.pid
            evidence["wrapperExit"] = B.finish_group(proc, limit)
            B.check_interruption()
        B.need(evidence["wrapperExit"] == 0 and not getattr(proc, "engine_leader_first", False)
               and not B.group_members(proc.pid), "follower guard exited without clean retirement")
        B.guard_log(job["preflight"], config)
        evidence["guardEnvironment"] = read_follower_guard_environment(wrapper)
        live_child_config(job, binding["path"], paired=True, follower=True, guard_environment=evidence["guardEnvironment"],
                          operating_deadline=limit)
        B.need(read_guarded_job(binding["path"], binding["sha256"]) == job, "changed follower request after guard")
        B.remaining(limit)
    except BaseException as exc:
        evidence["error"] = str(exc)
        if proc is not None:
            try:
                B.finish_owned(journal, proc, "follower-guard", None, exc, deadline=min(cutoff, B.paired_cutoff(config)))
            except B.Invalid as cleanup:
                evidence["error"] = str(cleanup)
            evidence["wrapperExit"] = proc.returncode
        raise B.Invalid(evidence["error"]) from exc
    finally:
        primary = sys.exc_info()[1]
        try:
            B.write(wrapper.with_name("follower-guard.json"), B.frame(evidence))
        except (B.Invalid, OSError, ValueError) as exc:
            if primary is None:
                raise
            raise B.Invalid(str(primary) + "; follower guard evidence: " + str(exc)) from primary
    return evidence


def guarded_pair(leader, path, expected_sha, lifetime):
    binding = leader["sibling"]
    B.fields(binding, "path sha256")
    paths = (path, binding["path"])
    for value in paths:
        B.components(value)
    follower = read_guarded_job(binding["path"], binding["sha256"])
    jobs = (leader, follower)
    B.need(all(job["intent"] == B.FAMILY_INTENT and job["task"] == "draw" for job in jobs),
           "unexpected paired guarded job")
    freezes = []
    left = live_child_config(leader, path, paired=True, verified_freezes=freezes, lifetime=lifetime)
    right = live_child_config(follower, binding["path"], paired=True, follower=True, verified_freezes=freezes)
    outer = Path(path).parents[3]
    policy = B.DRAW_PAIRS[left["parallelDrawing"]].get(left["groupIndex"])
    B.need(policy is not None and policy.follower == right["groupIndex"]
           and dict(left, groupIndex=right["groupIndex"]) == right and Path(binding["path"]).parents[3] == outer
           and re.fullmatch(r"engine-[0-9a-f-]{36}", outer.name)
           and all(job["work"]["deadlineNS"] == left["deadlineNS"] for job in jobs),
           "guarded jobs differ from the approved pair, outer root or deadline")
    B.directory_fact(outer, private=True)
    works = [job["work"] for job in jobs]
    slots = [work["reservation"] for work in works]
    B.need(all(slots[0][key] != slots[1][key] for key in ("run", "launch", "planSHA")),
           "paired reservations reuse a launch identity")
    folders = [slot[key] for slot in slots for key in ("home", "temp", "out")]
    B.need(len({(item["device"], item["inode"]) for item in folders}) == len({item["path"] for item in folders}) == 6,
           "paired reservations reuse a private directory")
    for work, config, request_path in B.strict_zip(works, (left, right), paths):
        group = outer / f"group-{config['groupIndex']}"
        B.need(Path(request_path).parent == group / "guards" / work["reservation"]["launch"]
               and all(work["reservation"][role]["path"] == str(group / "root" / name)
                       for role, name in (("home", "worker-home"), ("temp", "worker-temp"), ("out", "worker"))),
               "paired request or reservation is outside its canonical slot")
        B.directory_fact(Path(request_path).parent, private=True)
    B.need(B.parse(freezes[0][0])["selection"] == B.parse(freezes[1][0])["selection"],
           "paired jobs use different selection proof")
    cutoff = B.paired_cutoff(left)
    operating_deadline = cutoff - B.PAIRED_TEARDOWN_SECONDS
    guard_evidence = None

    def recheck_requests():
        B.need(read_guarded_job(path, expected_sha, allow_sibling=True) == leader
               and read_guarded_job(binding["path"], binding["sha256"]) == follower, "changed paired request")
        for freeze in freezes:
            require_family_freeze(freeze)

    def follower_guard(journal):
        nonlocal guard_evidence
        recheck_requests()
        guard_evidence = run_follower_guard(follower, binding, journal, operating_deadline, cutoff)
        recheck_requests()
        for authority in authorities:
            authority.verify_home()

    with contextlib.ExitStack() as reservations:
        descriptors = B.DrawDescriptors(reservations)
        home = reservations.enter_context(shared_home(left, tuple(work["root"] for work in works)))
        for slot in slots:
            B.check_reservation(slot, reservations, expect_empty=True)
        recheck_requests()
        authorities = [B.LaunchAuthority(config, work, "draw", home, family=True, verify_pair=recheck_requests,
                                         operating_deadline=operating_deadline)
                       for config, work in B.strict_zip((left, right), works)]
        outcomes = B.launch_paired_draws(jobs, authorities, follower_guard, descriptors, operating_deadline, cutoff,
                                        policy=policy)
        try:
            B.check_interruption()
            recheck_requests()
            for authority in authorities:
                authority.verify_home()
        except (B.Invalid, OSError, ValueError, Cancelled) as exc:
            for outcome in outcomes:
                outcome["errors"].append(str(exc))
    outcomes[0]["guardEnvironment"] = dict(os.environ)
    outcomes[1]["guardEnvironment"] = guard_evidence["guardEnvironment"] if guard_evidence is not None else None
    failed_write = False
    with B.owned_transition():
        for job, outcome in B.strict_zip(jobs, outcomes):
            outcome["collectorPID"] = os.getpid()
            outcome["lockPID"] = os.getppid()
            try:
                B.write(job["outcome"], B.frame(outcome))
            except (B.Invalid, OSError, ValueError) as exc:
                failed_write = True
                print(str(exc), file=sys.stderr, flush=True)
        try:
            B.check_interruption()
        except Cancelled as exc:
            print(str(exc), file=sys.stderr, flush=True)
            return 2
    return 2 if failed_write else 0


def guarded_entry(path, expected_sha, offline=None, *, lifetime=None):
    job = read_guarded_job(path, expected_sha, allow_sibling=offline is None)
    config = job["config"]
    work = job["work"]
    if offline is None:
        B.need(config.get("offline") is False, "offline request refused at live collector entry")
        if "sibling" in job:
            return guarded_pair(job, path, expected_sha, lifetime)
        config = live_child_config(job, path, lifetime=lifetime)
    else:
        expected, provider = offline
        B.need(config.get("offline") is True and job == expected, "offline request differs from parent-retained authority")
        provider.validate(config)
        if config.get("familyDiagnostic"):
            verify_family_guard_environment(config, work, dict(os.environ))
    deadline(config, work["deadlineNS"])
    try:
        with shared_home(config, (work["root"],)) as home:
            family = job["intent"] == B.FAMILY_INTENT
            B.need(not family or (job["task"] == "draw" and config.get("familyDiagnostic") is True),
                   "family draw outside separate authority")
            authority = B.LaunchAuthority(config, work, job["task"], home, family)
            if offline is not None:
                config = local("snapshot_engine_rehearsal").exec_argument_fault(config, work, job["task"], provider, B)
            if job["task"] in B.SELECTION_ORDER:
                outcome = B.launch_selection(work, job["task"], config, job["preflight"], authority)
            else:
                B.need(job["task"] == "draw" and job["intent"] in ("wv3", "coordinator", B.FAMILY_INTENT),
                       "unexpected guarded job")
                outcome = B.launch_draw(work, work["reservation"], config, job["preflight"], authority, family)
            authority.verify_home()
    except (B.Invalid, ValueError, OSError, Cancelled, subprocess.SubprocessError) as exc:
        selection_exit = Path(work["root"]) / "exit.json"
        observed = B.parse(B.read(selection_exit)) if job["task"] in B.SELECTION_ORDER and selection_exit.is_file() else {}
        outcome = {"pid": observed.get("pid"), "helperExit": observed.get("helperExit"), "errors": [str(exc)]}
    if job["intent"] == B.FAMILY_INTENT:
        outcome["guardEnvironment"] = dict(os.environ)
    B.write(job["outcome"], B.frame(outcome))
    return 0


def candidate_binding(config):
    if "protectedComparison" in config:
        with B.protection(config, full=False) as protected:
            return selection_candidate_binding(config, protected)
    return selection_candidate_binding(config, None)


def selection_candidate_binding(config, protected):
    driver = Path(__file__)
    transport = HERE / "snapshot_engine_bench.py"

    def driver_pin(path):
        if protected is None:
            return B.digest_fact(path)
        with protected.open(path):
            fact = protected.file_pin(path)
            B.need(B.frame(fact) == B.frame(config["pins"][str(path)]), "changed mounted driver pin " + str(path))
        return fact

    binding = {"cwd": config["cwd"], "helper": config["pins"][config["helper"]], "bundle": config["pins"][config["bundle"]],
            "source": config["pins"][config["inventories"]["source"]], "environment": config["pins"][config["inventories"]["environment"]],
            "environmentVector": config["environment"], "sharedHome": config["sharedHome"], "driver": driver_pin(driver),
            "bundleMembers": {path: fact for path, fact in config["pins"].items()
                              if not config["offline"] and strictly_below(path, config["bundleRoot"])},
            "transport": driver_pin(transport),
            "guard": {key: value for key, value in config["guard"].items() if key not in ("deadlineEpoch", "deadlineNS", "selectionDeadlineNS", "day")},
            "guardPins": { path: config["pins"][path] for path in
                           [arg for command in ("lock", "power", "locked", "watchdog")
                            for arg in config["guard"].get(command, []) if arg in config["pins"]]
                           + ([config["guard"]["preflight"]] if not config["offline"] else []) },
            "pins": list(B.PINS)}
    if "ordered" in config:
        ordered = config["ordered"]
        binding["ordered"] = {"inputSHA": config["inputSHA"], "first": ordered["first"], "count": ordered["count"],
                              **{key: config["pins"][ordered[key]] for key in ("catalog", "schedule")}}
    return binding


def selection_validate(proof_path, config):
    if "protectedComparison" in config:
        with B.protection(config, full=False) as protected:
            return selection_records(proof_path, config, protected)
    return selection_records(proof_path, config, None)


def selection_records(proof_path, config, protected):
    def authority(case_config):
        # The selected test identity and the later draw group are derived after selection.
        return B.frame({key: value for key, value in case_config.items() if key not in ("fullID", "selector", "groupIndex")})

    approved = authority(config) if protected is not None else None
    proof = B.parse(B.read(proof_path))
    B.fields(proof, "version candidate cases files fullID listingSHA selector")
    B.need(proof["version"] == 1 and proof["candidate"] == selection_candidate_binding(config, protected) and
           [case["case"] for case in proof["cases"]] == list(B.SELECTION_ORDER), "incompatible or incomplete reviewed selection")
    for binding in proof["files"]:
        B.need(B.digest_fact(binding["path"], empty=True) == binding, "changed selection evidence " + binding["path"])
    known = {binding["path"] for binding in proof["files"]}
    B.need(len(known) == len(proof["files"]), "duplicate selection evidence path")
    pids = set()
    for record in proof["cases"]:
        case, folder = record["case"], Path(record["root"])
        expected_files = {"swift-test.log", "channel.jsonl", "exec.json", "spawn.json", "exit.json", "wrapper-result.json",
                          "preflight.log", "wrapper.log", "request.json", "outcome.json"}
        if case != "listing":
            expected_files.add("plan.json")
        B.need({str(folder / leaf) for leaf in expected_files} <= known, "unsealed selection evidence")
        bind = B.parse(B.read(folder / "exit.json"))
        spawn = B.parse(B.read(folder / "spawn.json"))
        guard = B.parse(B.read(folder / "wrapper-result.json"))
        outcome = B.parse(B.read(folder / "outcome.json"))
        execution = B.parse(B.read(folder / "exec.json"))
        B.need(spawn == {"pid": bind["pid"]} and type(bind["pid"]) is int and bind["pid"] > 0 and bind["pid"] not in pids,
               "invalid or reused selection PID")
        pids.add(bind["pid"])
        B.need(guard["wrapperExit"] == 0 and guard["error"] is None and guard["collector"] == outcome and
               outcome == {"pid": bind["pid"], "helperExit": bind["helperExit"], "errors": []},
               "unproved selection guard, wrapper or helper outcome")
        case_config = B.parse(B.read(folder / "request.json"))["config"]
        B.need(("protectedComparison" in case_config) == (protected is not None), "selection case protection mode changed")
        if protected is not None:
            B.need(authority(case_config) == approved, "selection case protected authority changed")
        B.need(selection_candidate_binding(case_config, protected) == proof["candidate"], "selection case inputs changed")
        B.guard_log(folder / "preflight.log", case_config)
        if not config["offline"]:
            B.need(has_positive_power(B.read(folder / "wrapper.log")), "unproved selection power guard")
        raw_log = B.read(folder / "swift-test.log")
        B.selection_log(case, raw_log, bind["helperExit"])
        if case == "listing":
            test_id = B.listing_id(raw_log, bind["helperExit"])
            B.need((test_id, B.sha(raw_log), B.selector(test_id)) == (proof["fullID"], proof["listingSHA"], proof["selector"]),
                   "reviewed listing differs from exact selection identity")
            selected = None
            plan_bytes = None
        else:
            selected = proof["selector"]
            if case == "nonmatch":
                selected = selected.replace(r"liveCanaryIsolatedWorker\(\)", r"liveCanaryIsolatedWorkerWV2DoesNotExist\(\)")
            plan_bytes = B.read(folder / "plan.json")
            plan = B.parse(plan_bytes)
            B.need(plan["selector"] == selected and plan["controls"] == [] and
                   plan["request"] == ("throw-v1" if case == "throw" else "select-v1"), "wrong sealed selection plan")
        B.need(execution["argv"] == B.helper_vector(config["bundle"], selected, worker=True, listing=case == "listing") and
               execution["executable"] == config["helper"] and execution["cwd"] == config["cwd"] and
               execution["helperSHA"] == config["pins"][config["helper"]]["sha256"] and execution["bundleSHA"] == config["bundleSHA"],
               "wrong sealed selection launch")
        B.check_selection_frames(case, B.rows(folder / "channel.jsonl"), plan_bytes, bind["pid"])
    return proof


def selection_limit(config, now_ns):
    end = min(config["deadlineNS"], now_ns + SELECTION_LIMIT_NS)
    return end if config["offline"] else min(end, config["guard"]["selectionDeadlineNS"])


def selection(config, outer, provider=None):
    settings = config["selection"]
    if settings["mode"] == "reviewed":
        return settings["proof"], selection_validate(settings["proof"], config)
    base = B.private_dir(outer / "selection")
    max_deadline = selection_limit(config, B.deadline_now_ns())
    case_config = dict(config)
    proof = {"version": 1, "candidate": candidate_binding(config), "cases": [], "files": []}
    for case in B.SELECTION_ORDER:
        folder = B.private_dir(base / case)
        home = B.private_dir(folder / "home")
        temporary = B.private_dir(folder / "tmp")
        run = B.ident()
        context = selection_context(config, run)
        work = {"run": run, "root": str(folder), "home": str(home), "temp": str(temporary),
                "context": B.sha(context), "deadlineNS": max_deadline, "launch": B.ident(), "generation": B.ident(),
                "items": [{"ordinal": n, "state": state, "occurrence": B.ident()} for n, state in enumerate(B.STATES, 1)]}
        B.write(folder / "context.tsv", context)
        if case != "listing":
            B.need(B.digest_fact(base / "listing-identity.json") == frozen_listing, "listing seal changed before selection case")
            B.need(B.digest_fact(base / "listing/swift-test.log")["sha256"] == proof["listingSHA"], "raw listing changed")
            B.write(folder / "plan.json", B.frame(B.selection_plan(work, case_config, case)))
        result = execute_guarded(case_config, work, "selection", case, folder, provider)
        B.need(result["error"] is None and result["collector"] is not None, result["error"] or "no selection collector")
        B.need(not result["collector"]["errors"], "; ".join(result["collector"]["errors"]))
        if case == "listing":
            raw = B.read(folder / "swift-test.log")
            full_id = B.listing_id(raw, result["collector"]["helperExit"])
            proof.update(fullID=full_id, listingSHA=B.sha(raw), selector=B.selector(full_id))
            case_config.update(fullID=full_id, selector=proof["selector"])
            identity = {"fullID": full_id, "listingSHA": B.sha(raw), "selector": B.selector(full_id),
                        "candidate": proof["candidate"], "listing": B.digest_fact(folder / "swift-test.log"),
                        "execution": B.digest_fact(folder / "exec.json"), "guard": result}
            B.write(base / "listing-identity.json", B.frame(identity))
            frozen_listing = B.digest_fact(base / "listing-identity.json")
        proof["cases"].append({"case": case, "root": str(folder)})
    proof["files"] = [B.digest_fact(p, empty=True) for p in sorted(walk_files(base))]
    path = base / "proof.json"
    B.write(path, B.frame(proof))
    return str(path), selection_validate(path, config)


def create_family_freeze(path, raw):
    with B.directory(path.parent) as parent:
        fd = os.open(path.name, os.O_RDWR | os.O_CREAT | os.O_EXCL | B.NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=parent)
        with os.fdopen(fd, "w+b") as file:
            created = B.validate_fd(fd, path, False)
            B.need(file.write(raw) == len(raw), "short family freeze write")
            file.flush()
            before = B.validate_fd(fd, path, False)
            file.seek(0)
            readback = file.read()
            after = B.validate_fd(fd, path, False)
            named = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
            B.need(readback == raw and (created.st_dev, created.st_ino) == (before.st_dev, before.st_ino)
                   and (named.st_dev, named.st_ino) == (after.st_dev, after.st_ino)
                   and before.st_size == after.st_size == len(raw)
                   and before.st_mtime_ns == after.st_mtime_ns and before.st_ctime_ns == after.st_ctime_ns,
                   "changed family freeze at creation")
            proof = MappingProxyType({"path": str(path), "device": created.st_dev, "inode": created.st_ino,
                                      "length": len(raw), "sha256": B.sha(raw)})
    return raw, proof


def require_family_freeze(original):
    raw, proof = original
    try:
        actual, binding = B.file_fact(proof["path"])
    except (B.Invalid, OSError, ValueError) as exc:
        raise B.Invalid("family freeze cannot be verified: " + str(exc)) from exc
    B.need(binding == proof and actual == raw, "family freeze differs from original creation proof")


def prepare(config, outer, intent, selection_path, proof, *, verified_inventories=None):
    group = B.ordered_group(config)[0] if "ordered" in config else {
        "theme": "dark", "states": B.FAMILY_STATES if intent == B.FAMILY_INTENT else B.STATES}
    root = B.private_dir(outer / "root")
    observation = B.private_dir(outer / "observation")
    B.private_dir(root / "guards")
    run, launch, generation = B.ident(), B.ident(), B.ident()
    inventories = launch_context(config, run, verified_inventories)
    for name, raw in inventories.items():
        B.write(root / name, raw)
    context = B.sha(inventories["context.tsv"])
    family = intent == B.FAMILY_INTENT
    reservations = []
    controls = () if family else B.CONTROLS
    for index, (state, side) in enumerate((*controls, (None, None)), 1):
        worker = state is None
        names = ("worker-home", "worker-temp", "worker") if worker else (
            f"control-home-{index}", f"control-temp-{index}", f"control-{index}")
        home, temp, out = (B.directory_fact(B.private_dir(root / name), private=True) for name in names)
        reservations.append({"version": 1, "run": run, "launch": launch if worker else B.ident(), "role": "worker" if worker else "control",
                             "state": state, "side": side, "home": home, "temp": temp, "out": out})
    plan = {"version": 1, "run": run, "context": context,
            "request": B.FAMILY_REQUEST if family else "draw-v1", "selector": proof["selector"],
            "launch": launch, "slot": 1, "generation": generation, "attempt": 1, "theme": group["theme"], "batch": 1,
            "home": reservations[-1]["home"]["path"], "out": reservations[-1]["out"]["path"],
            "items": [{"ordinal": index, "occurrence": B.ident(), "state": state}
                      for index, state in enumerate(group["states"], 1)],
            "controls": [dict({k: r[k] for k in ("launch", "state", "side")}, home=r["home"]["path"], out=r["out"]["path"])
                         for r in reservations[:-1]]}
    plan_bytes = B.frame(plan)
    plan_sha = B.sha(plan_bytes)
    B.write(root / "plan.json", plan_bytes)
    for r in reservations:
        r["planSHA"] = plan_sha
        B.write(observation / (r["launch"] + ".reservation.json"), B.frame(r))
        B.write(observation / (r["launch"] + ".receipts.jsonl"), b"")
    work = {"root": str(root), "observation": str(observation), "run": run,
            "deadlineNS": config["deadlineNS"]}
    for directory, name in ((observation, "journal.jsonl"), (root, "witness.jsonl"), (root, "channel.jsonl")):
        B.write(directory / name, b"")
    config = dict(config, fullID=proof["fullID"], selector=proof["selector"])
    freeze = {"version": 1, "run": run, "intent": intent, "context": context, "planSHA": plan_sha,
              "selection": B.digest_fact(selection_path), "config": config, "reservations": reservations,
              "root": str(root), "observation": str(observation), "outer": str(outer),
              "originalInputs": [B.digest_fact(root / name) for name in (*inventories, "plan.json")]}
    original_freeze = None
    if family:
        original_freeze = create_family_freeze(observation / "freeze.json", B.frame(freeze))
    else:
        B.write(observation / "freeze.json", B.frame(freeze))
    for r in reservations:
        journal = B.Journal(work, r["launch"])
        journal.observe("reservation-frozen", r)
        expected = {key: r[key] for key in ("state", "side", "planSHA")}
        expected.update(home=r["home"]["path"], out=r["out"]["path"])
        journal.witness("reserve", expected)
    return work, freeze, original_freeze


def control_gate(freeze, state, journal):
    controls = [r for r in freeze["reservations"] if r["state"] == state]
    root = Path(freeze["root"])
    evidence = B.rows(root / "witness.jsonl")
    paths = []
    for r in controls:
        closed = [entry["data"]["artifacts"] for entry in evidence
                  if entry["kind"] == "close" and entry["launch"] == r["launch"]]
        B.need(len(closed) == 1, "control A/B scope did not close")
        actual = {}
        for proof in closed[0]:
            role = proof["role"]
            path = root / proof["path"]
            if role in ("png", "results.tsv"):
                actual[role], fact = B.file_fact(path, relative=root)
            else:
                fact = B.digest_fact(path, role == "compare.log", relative=root)
            B.need(dict(fact, role=role) == proof, "changed A/B original")
        refs = "Tests/Snapshots/" + state + ".png" in freeze["config"]["references"]
        row, _ = B.result_row(actual["results.tsv"], state, refs)
        paths.append((actual["png"], row))
    result = {"state": state, "fileEqual": paths[0][0] == paths[1][0], "rowEqual": paths[0][1] == paths[1][1]}
    journal.observe("control-gate", result)
    B.need(result["fileEqual"] and result["rowEqual"], "control A/B differs: " + state)


def run_readers(config, root, report, intent):
    results = []
    for name in (("verify",) if config["offline"] else ("verify", "liveCanary")):
        log = report / (name + ".stderr")
        output = report / (name + ".json")
        env = {} if name == "verify" else {"MACDASH_LIVE": "1"}
        argv = [config["check"], "--" + name, str(root), config["fullID"], config["bundleSHA"]]
        B.need(B.digest_fact(config["check"]) == config["pins"][config["check"]], "changed reader executable")
        with output.open("xb") as out, log.open("xb") as err:
            proc = subprocess.Popen(argv, stdout=out, stderr=err, env=env, cwd=config["cwd"],
                                    stdin=subprocess.DEVNULL, start_new_session=True)
            try:
                code = proc.wait(timeout=deadline(config, config["deadlineNS"]))
            except (Cancelled, B.Invalid, subprocess.TimeoutExpired):
                B.stop_group(proc)
                code = proc.returncode
            finally:
                B.stop_group(proc)
        results.append({"mode": name, "argv": argv, "pid": proc.pid, "exit": code, "intent": intent,
                        "stdout": B.digest_fact(output, empty=True), "stderr": B.digest_fact(log, empty=True)})
    return results


def raw_seal(freeze, work, collection_errors, reader_reports=None):
    root = Path(freeze["root"])
    observation = Path(freeze["observation"])
    errors = []
    files = []
    directories = []
    def walk_error(error):
        errors.append(str(error))

    for top in (root, observation):
        onerror = walk_error if "protectedComparison" in freeze["config"] else None
        for directory, children, leaves in os.walk(top, followlinks=False, onerror=onerror):
            try:
                directories.append(B.directory_fact(directory))
            except (B.Invalid, OSError, ValueError) as exc:
                errors.append(str(exc))
                children[:] = []
                continue
            for name in sorted(leaves):
                try:
                    files.append(B.digest_fact(Path(directory) / name, empty=True))
                except (B.Invalid, OSError, ValueError) as exc:
                    errors.append(str(exc))
    files.sort(key=lambda binding: binding["path"].encode())
    directories.sort(key=lambda binding: binding["path"].encode())
    return {"version": 1, "run": work["run"], "intent": freeze["intent"], "files": files,
            "directories": directories, "errors": errors, "collectionErrors": collection_errors, "readers": reader_reports}


def check_seal_membership(freeze, seal):
    roots = {Path(freeze[key]) for key in ("root", "observation")}
    folders = {Path(binding["path"]): set() for binding in seal["directories"]}
    B.need(roots <= folders.keys(), "missing protected raw seal roots")
    for child in folders.keys() - roots:
        B.need(child.parent in folders, "orphan protected raw seal directory")
        folders[child.parent].add(child.name)
    for pin in seal["files"]:
        child = Path(pin["path"])
        if child.parent in folders:
            folders[child.parent].add(child.name)
        else:
            B.need(not any(strictly_below(child, root) for root in roots), "orphan protected raw seal file")
    for folder, children in folders.items():
        with B.directory(folder) as fd:
            B.need(set(os.listdir(fd)) == children, "changed sealed comparison directory membership " + str(folder))


def selection_failure(config, outer, intent, error, collection=None):
    selection_root = outer / "selection"
    report_dir = outer / "report"
    errors = [{"launch": None, "reason": str(error)}]
    files, attempts = [], []
    names = []
    try:
        with B.directory(selection_root) as fd:
            names = os.listdir(fd)
    except FileNotFoundError:
        pass
    except (B.Invalid, OSError, ValueError) as exc:
        errors.append({"launch": None, "reason": "selection evidence membership: " + str(exc)})
    for case in B.SELECTION_ORDER:
        folder = selection_root / case
        attempt = {"case": case, "root": str(folder), "attempted": case in names, "files": {},
                   "wrapper": None, "exec": None, "spawn": None, "exit": None, "channel": None, "outcome": None, "missing": {}}
        for role, basename in (("wrapper", "wrapper-result.json"), ("exec", "exec.json"), ("spawn", "spawn.json"),
                               ("exit", "exit.json"), ("channel", "channel.jsonl"), ("outcome", "outcome.json"),
                               ("preflight", "preflight.log"), ("log", "swift-test.log"), ("wrapperLog", "wrapper.log")):
            path = folder / basename
            try:
                binding = B.digest_fact(path, empty=True)
                attempt["files"][role] = binding
                files.append(binding)
                if role == "channel":
                    attempt[role] = B.rows(path)
                elif role not in ("preflight", "log", "wrapperLog"):
                    attempt[role] = B.parse(B.read(path))
            except (B.Invalid, OSError, ValueError) as exc:
                attempt["missing"][role] = str(exc) if attempt["attempted"] else "unattempted"
        attempts.append(attempt)
    known = {fact["path"] for fact in files}

    def collect(directory, members=None):
        try:
            with B.directory(directory) as fd:
                for name in sorted(os.listdir(fd) if members is None else members):
                    path = directory / name
                    try:
                        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                        if stat.S_ISDIR(info.st_mode):
                            collect(path)
                        elif str(path) not in known:
                            files.append(B.digest_fact(path, empty=True))
                    except (B.Invalid, OSError, ValueError) as exc:
                        errors.append({"launch": None, "reason": "selection evidence " + str(path) + ": " + str(exc)})
        except (B.Invalid, OSError, ValueError) as exc:
            errors.append({"launch": None, "reason": "selection evidence " + str(directory) + ": " + str(exc)})

    if names:
        collect(selection_root, names)
    seal = report_dir / "raw-seal.json"
    status = {"version": 1, "run": None, "intent": intent, "outer": str(outer), "committed": 0,
              "status": 2, "pins": config["pins"], "planned": [], "actual": [], "readers": [], "reconciliation": None,
              "selectionAttempts": attempts, "publication": {"state": "absent", "path": None}, "errors": errors,
              "proofs": {"seal": str(seal), "selection": None, "freeze": None, "decision": None}}
    if intent == B.FAMILY_INTENT:
        status.update(diagnosticOnly=True, prefix=[], started=None, unstarted=[], missing=[])
        if "ordered" in config:
            first, count = (config["ordered"][key] for key in ("first", "count"))
            status.update(requested={"first": first, "count": count}, groups=[], observed=0,
                          unstartedGroups=list(range(first, first + count)))
    if collection is not None:
        status.update(collection)
        status["requested"]["draws"] = len(collection["rows"])
    try:
        B.write(seal, B.frame({"version": 1, "run": None, "intent": intent, "files": files,
                               "selectionAttempts": attempts, "collectionErrors": errors}))
    except (B.Invalid, OSError, ValueError) as exc:
        errors.append({"launch": None, "reason": "selection seal output: " + str(exc)})
    try:
        B.write(report_dir / "report.json", B.frame(status))
    except (B.Invalid, OSError, ValueError) as exc:
        errors.append({"launch": None, "reason": "selection evidence output: " + str(exc)})
    return 2, status


def run(config, scratch, intent, offline_hooks=None, provider=None):
    B.need(intent in ("wv3", "coordinator", B.FAMILY_INTENT) and
           (intent == B.FAMILY_INTENT) == (config.get("familyDiagnostic") is True)
           and config["offline"] == (provider is not None) and
           (config["offline"] or offline_hooks is None), "invalid execution intent or provider")
    B.need(str(scratch).startswith("/private/tmp/"), "scratch must be under canonical /private/tmp")
    B.directory_fact(scratch, private=True)
    outer = B.private_dir(Path(scratch) / ("engine-" + B.ident()))
    B.private_dir(outer / "report")
    collection = None
    with contextlib.ExitStack() as stack:
        try:
            if "ordered" in config:
                scheduled, _, _, schedule_version = B.ordered_inputs_version(config)
                if schedule_version == 2:
                    ordered = config["ordered"]
                    first, count = ordered["first"], ordered["count"]
                    collection = {"schedule": config["pins"][ordered["schedule"]], "failureGroups": [],
                                  "rows": [{"index": index, "theme": group["theme"], "state": group["states"][0],
                                            "disposition": "unstarted"}
                                           for index, group in enumerate(scheduled[first - 1:first - 1 + count], first)]}
            if provider is not None:
                provider.validate(config)
            home = stack.enter_context(shared_home(config, (str(outer),), initially_empty=True))
        except (B.Invalid, OSError, ValueError) as exc:
            return selection_failure(config, outer, intent, exc, collection)
        return run_owned(config, outer, intent, home, offline_hooks, provider, collection)


def run_owned(config, outer, intent, home, offline_hooks, provider, collection):
    errors = []
    coordinator = local("snapshot_engine_coordinator") if intent == "coordinator" else None
    invocation = coordinator.Invocation(intent) if coordinator else None
    try:
        if "ordered" in config:
            checked_inputs(config)
        selection_path, proof = selection(config, outer, provider)
        if "ordered" in config:
            return ordered_report(config, outer, selection_path, proof, home, offline_hooks, provider, collection)
        work, freeze, original_freeze = prepare(config, outer, intent, selection_path, proof)
        config = freeze["config"]
        if invocation is not None:
            invocation.reserve(work["run"], B.parse(B.read(Path(work["root"]) / "plan.json"))["items"])
    except (B.Invalid, OSError, ValueError, Cancelled, subprocess.SubprocessError) as exc:
        return selection_failure(config, outer, intent, exc, collection)
    root = Path(work["root"])
    observation = Path(work["observation"])
    report_dir = outer / "report"
    if intent == B.FAMILY_INTENT:
        return family_report(config, outer, work, freeze, original_freeze, selection_path, home, offline_hooks, provider)
    results = []
    ownership = B.LaunchAuthority(config, work, "draw", home)
    with contextlib.ExitStack() as stack:
        for r in freeze["reservations"]:
            B.check_reservation(r, stack, expect_empty=True)
        for i, r in enumerate(freeze["reservations"]):
            journal = B.Journal(work, r["launch"])
            try:
                if offline_hooks is not None:
                    offline_hooks("before-dispatch", freeze, r)
                checked_inputs(config)
                ownership.verify_home()
                if not config["offline"]:
                    B.approved_deadline(config)
                B.need(B.digest_fact(selection_path) == freeze["selection"], "selection proof changed before dispatch")
                selection_validate(selection_path, config)
                guard_base = outer / "guards"
                if i == 0:
                    B.private_dir(guard_base)
                    B.write(guard_base / "bench-day.txt", ((config["guard"].get("day") or "offline") + "\n").encode())
                folder = B.private_dir(guard_base / r["launch"])
                slot = dict(work, reservation=r)
                result = execute_guarded(config, slot, intent, "draw", folder, provider)
                journal = B.Journal(work, r["launch"])
                journal.observe("wrapper", result)
                results.append(dict(result, launch=r["launch"]))
                if invocation is not None and result["collector"] is not None and (result["collector"].get("terminal") or {}).get("result") == "stopped":
                    invocation.stop()
                B.need(result["error"] is None and result["collector"] is not None, result["error"] or "missing collector outcome")
                B.need(not result["collector"]["errors"], "; ".join(result["collector"]["errors"]))
                if i in (1, 3):
                    control_gate(freeze, r["state"], journal)
            except (B.Invalid, OSError, ValueError, Cancelled, subprocess.SubprocessError) as exc:
                errors.append({"launch": r["launch"], "reason": str(exc)})
                journal = B.Journal(work, r["launch"])
                journal.observe("dispatch-stop", errors[-1])
                break
    try:
        checked_inputs(config)
        ownership.verify_home()
        if not config["offline"]:
            B.approved_deadline(config)
        selection_validate(selection_path, config)
    except (B.Invalid, OSError, ValueError, Cancelled) as exc:
        errors.append({"launch": None, "reason": str(exc)})
    if offline_hooks is not None:
        offline_hooks("before-raw-seal", freeze, None)
    seals = raw_seal(freeze, work, list(errors))
    # Guard and wrapper logs are outside both trees and retained as original evidence.
    for p in sorted(walk_files(outer / "guards")) if (outer / "guards").exists() else ():
        seals["files"].append(B.digest_fact(p, empty=True))
    initial = report_dir / "raw-seal.json"
    B.write(initial, B.frame(seals))
    frozen_proofs = {"freeze": B.digest_fact(observation / "freeze.json"), "seal": B.digest_fact(initial)}
    if offline_hooks is not None:
        offline_hooks("before-reader", freeze, None)
    readers = []
    try:
        readers = run_readers(config, root, report_dir, intent)
    except (B.Invalid, ValueError, OSError, Cancelled, subprocess.SubprocessError) as exc:
        errors.append({"launch": None, "reason": str(exc)})
    reader_path = report_dir / "readers.json"
    B.write(reader_path, B.frame({"readers": readers}))
    frozen_proofs["readers"] = B.digest_fact(reader_path)
    if offline_hooks is not None:
        offline_hooks("before-reconcile", freeze, None)
    reconcile = HERE / "snapshot_engine_reconcile.py"
    decision_path = report_dir / "decision.json"
    python = str(Path(sys.executable).resolve()) if config["offline"] else config["python"]
    argv = [python, "-IB", str(reconcile), str(observation / "freeze.json"),
            str(initial), str(reader_path), str(decision_path),
            *[frozen_proofs[key]["sha256"] for key in ("freeze", "seal", "readers")]]
    reconciliation = None
    try:
        if not config["offline"]:
            for program in (python, str(reconcile)):
                B.need(B.digest_fact(program) == config["pins"][program], "unapproved reconciliation executable or source")
        proc = subprocess.Popen(argv, cwd=config["cwd"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                start_new_session=True)
        try:
            code = proc.wait(timeout=deadline(config, config["deadlineNS"]))
        finally:
            B.stop_group(proc)
        reconciliation = B.parse(B.read(decision_path))
        B.need(code == reconciliation["status"], "reconciler raw exit disagrees with decision")
        if offline_hooks is not None:
            offline_hooks("before-decision-binding", freeze, decision_path)
        frozen_proofs["decision"] = B.digest_fact(decision_path)
    except (B.Invalid, OSError, ValueError, Cancelled, subprocess.SubprocessError) as exc:
        errors.append({"launch": None, "reason": str(exc)})
    publication = {"state": "absent", "path": None}
    committed = 0
    result_code = 2 if errors or reconciliation is None else reconciliation["status"]
    if invocation is not None and result_code != 0:
        invocation.stop()
        if offline_hooks is not None:
            try:
                offline_hooks("after-authorization-stop", freeze, (frozen_proofs, invocation))
            except (B.Invalid, OSError, ValueError, Cancelled) as exc:
                errors.append({"launch": None, "reason": str(exc)})
    if result_code == 0 and intent == "coordinator":
        try:
            if offline_hooks is not None:
                offline_hooks("before-publication", freeze, decision_path)
            publication = coordinator.publish(freeze, frozen_proofs, offline_hooks, invocation)
            committed = publication["committed"]
            if "error" in publication:
                errors.append({"launch": None, "reason": publication["error"]})
                result_code = 2
        except coordinator.PublicationUnknown as exc:
            errors.append({"launch": None, "reason": str(exc)})
            publication = {"state": "unknown", "path": str(outer / "result")}
            result_code = 2
        except (B.Invalid, OSError, ValueError, Cancelled) as exc:
            errors.append({"launch": None, "reason": str(exc)})
            result_code = 2
    report = {"version": 1, "outer": str(outer), "run": work["run"], "context": freeze["context"], "intent": intent,
              "pins": config["pins"], "planned": freeze["reservations"], "actual": results, "readers": readers,
              "reconciliation": reconciliation, "committed": committed, "publication": publication,
              "errors": errors + (reconciliation["errors"] if reconciliation is not None else []),
              "proofs": {"freeze": str(observation / "freeze.json"), "seal": str(initial), "decision": str(decision_path),
                         "selection": selection_path}, "status": result_code}
    try:
        if offline_hooks is not None:
            offline_hooks("before-report", freeze, decision_path)
        B.write(report_dir / "report.json", B.frame(report))
    except (B.Invalid, OSError, ValueError, Cancelled) as exc:
        report["errors"].append({"launch": None, "reason": "report output: " + str(exc)})
        report["status"] = result_code = 2
    return result_code, report


def family_dispatch(config, outer, work, freeze, original_freeze, selection_path, home, offline_hooks, stack):
    root = Path(work["root"])
    reservation, = freeze["reservations"]
    B.check_reservation(reservation, stack, expect_empty=True)
    if offline_hooks is not None:
        offline_hooks("before-dispatch", freeze, reservation)
    B.family_plan(root, reservation, config)
    B.need(B.digest_fact(selection_path) == freeze["selection"], "family selection proof changed before dispatch")
    selection_validate(selection_path, config)
    if not config["offline"]:
        B.approved_deadline(config)
    ownership = B.LaunchAuthority(config, work, "draw", home, family=True)
    ownership.verify_home()
    guard_base = B.private_dir(outer / "guards")
    folder = B.private_dir(guard_base / reservation["launch"])
    slot = dict(work, reservation=reservation)
    require_family_freeze(original_freeze)
    return ownership, slot, folder


def family_postcheck(config, work, freeze, selection_path, ownership, slot, result, outcome):
    reservation, = freeze["reservations"]
    root = Path(work["root"])
    B.need(result["collector"] is not None, "missing family collector outcome")
    B.need(type(outcome.get("guardEnvironment")) is dict, "missing family guard environment")
    verify_family_guard_environment(config, slot, outcome["guardEnvironment"])
    ownership.verify_home()
    B.family_plan(root, reservation, config)
    checked_inputs(config)
    selection_validate(selection_path, config)
    B.need(B.digest_fact(selection_path) == freeze["selection"], "changed family selection after draw")


def family_report(config, outer, work, freeze, original_freeze, selection_path, home, offline_hooks, provider):
    root = Path(work["root"])
    plan = B.parse(B.read(root / "plan.json"))
    reservation, = freeze["reservations"]
    errors = []
    result = None
    outcome = {}
    journal = B.Journal(work, reservation["launch"])
    try:
        with contextlib.ExitStack() as stack:
            ownership, slot, folder = family_dispatch(config, outer, work, freeze, original_freeze, selection_path,
                                                      home, offline_hooks, stack)
            try:
                result = execute_guarded(config, slot, B.FAMILY_INTENT, "draw", folder, provider)
                journal = B.Journal(work, reservation["launch"])
                journal.observe("wrapper", result)
                outcome = result["collector"] or {}
                if result["error"] is not None:
                    errors.append(result["error"])
                errors.extend(outcome.get("errors", []))
                if offline_hooks is not None:
                    offline_hooks("after-draw", freeze, reservation)
            finally:
                try:
                    require_family_freeze(original_freeze)
                except B.Invalid as exc:
                    errors.append(str(exc))
            family_postcheck(config, work, freeze, selection_path, ownership, slot, result, outcome)
    except (B.Invalid, OSError, ValueError, KeyError, Cancelled, subprocess.SubprocessError) as exc:
        errors.append(str(exc))
        journal.observe("dispatch-stop", {"reason": str(exc)})
    return close_family_report(outer, work, freeze, original_freeze, plan, journal, result, outcome, errors)


def close_family_report(outer, work, freeze, original_freeze, plan, journal, result, outcome, errors):
    root = Path(work["root"])
    observation = Path(work["observation"])
    observed = outcome.get("diagnostic", {})
    prefix = observed.get("prefix", [])
    active = observed.get("active")
    actual = observed.get("actual", [])
    terminal = outcome.get("terminal") or {}
    planned = plan["items"]
    started = len(prefix) + (active is not None)
    missing = [{"occurrence": item["occurrence"], "side": "observation",
                "reason": "started without acknowledgment" if item["ordinal"] == started and active is not None else "unstarted"}
               for item in planned[len(prefix):]]
    missing.extend({"occurrence": item["occurrence"], "side": "reference", "reason": "comparison unavailable"}
                   for item in actual if "reference" not in item)
    try:
        require_family_freeze(original_freeze)
        seal = raw_seal(freeze, work, list(errors))
        original = original_freeze[1]
        B.need([entry for entry in seal["files"] if entry["path"] == original["path"]] == [original],
               "family freeze seal entry differs from original creation proof")
        for top in (outer / "guards", outer / "selection"):
            if top.exists():
                for path in walk_files(top):
                    seal["files"].append(B.digest_fact(path, empty=True))
        errors.extend(seal["errors"])
        for proof in [*seal["files"], *freeze["originalInputs"], freeze["selection"]]:
            B.need(B.digest_fact(proof["path"], empty=True) == proof, "changed retained family file " + proof["path"])
        for item in actual:
            for proof in item.get("originals", []):
                B.need(journal.binding(proof["role"], root / proof["path"]) == proof, "changed original family artifact")
        B.write(outer / "report/raw-seal.json", B.frame(seal))
        if "protectedComparison" in freeze["config"] and not errors and terminal.get("result") == "complete":
            check_seal_membership(freeze, seal)
            B.comparison_closure(freeze, actual, seal)
    except (B.Invalid, OSError, ValueError, KeyError, TypeError, Cancelled) as exc:
        if str(exc) not in errors:
            errors.append(str(exc))
    try:
        require_family_freeze(original_freeze)
    except B.Invalid as exc:
        if str(exc) not in errors:
            errors.append(str(exc))
    status = 2
    if not errors:
        if terminal.get("result") == "complete" and len(actual) == len(prefix) == len(planned) and not missing:
            status = 0
        elif terminal.get("result") == "stopped":
            status = 1
        else:
            errors.append("incomplete family terminal or observations")
    report = {"version": 1, "intent": B.FAMILY_INTENT, "diagnosticOnly": True, "outer": str(outer), "run": plan["run"],
              "status": status, "committed": 0, "publication": {"state": "absent", "path": None}, "planned": planned,
              "actual": actual, "prefix": prefix, "started": active, "unstarted": planned[started:], "missing": missing,
              "errors": errors, "cleanupLog": observed.get("cleanupLog", []), "terminal": terminal, "wrapper": result,
              "proofs": {"selection": freeze["selection"], "freeze": str(observation / "freeze.json"),
                         "originalFreeze": dict(original_freeze[1]),
                         "seal": str(outer / "report/raw-seal.json")}}
    report_path = outer / "report/report.json"
    B.write(report_path, B.frame(report))
    B.need(B.read(report_path) == B.frame(report), "family diagnostic report changed at closure")
    return status, report


def check_ordered_seal(closure, *, protected=False):
    report, seal = (closure[key] for key in ("report", "seal"))
    B.need(B.digest_fact(report["path"]) == report, "changed ordered group report or seal")
    seal_bytes, seal_pin = B.file_fact(seal["path"])
    B.need(seal_pin == seal, "changed ordered group report or seal")
    evidence = B.parse(seal_bytes)
    for pin in evidence["files"]:
        B.need(B.digest_fact(pin["path"], empty=True) == pin, "changed sealed group file " + pin["path"])
    for binding in evidence["directories"]:
        B.need(B.directory_fact(binding["path"]) == binding, "changed sealed group directory " + binding["path"])
    if protected and closure["status"] == 0:
        data, pin = B.file_fact(report["path"])
        summary = B.parse(data)
        group = Path(report["path"]).parent.parent
        freeze_path = group / "observation/freeze.json"
        freeze_bytes, original = B.file_fact(freeze_path)
        freeze = B.parse(freeze_bytes)
        B.need(pin == report and summary["status"] == 0 and summary["proofs"]["originalFreeze"] == original
               and freeze["root"] == str(group / "root") and freeze["observation"] == str(freeze_path.parent)
               and "protectedComparison" in freeze["config"] and not evidence["errors"] and not evidence["collectionErrors"],
               "protected ordered report or raw seal lacks original closure")
        check_seal_membership(freeze, evidence)
        B.comparison_closure(freeze, summary["actual"], evidence)


def ordered_draw_pair(config, outer, indices, selection_path, selection_pin, proof, home, verify_selection):
    failure = (B.Invalid, OSError, ValueError, KeyError, IndexError, TypeError, Cancelled, subprocess.SubprocessError)
    prepared = []
    errors = []
    unstarted = set(indices)
    closures = []
    with contextlib.ExitStack() as stack:
        try:
            for index in indices:
                inventories = verify_selection()
                group = B.private_dir(outer / f"group-{index}")
                B.private_dir(group / "report")
                work, freeze, original = prepare(dict(config, groupIndex=index), group, B.FAMILY_INTENT,
                                                  selection_path, proof, verified_inventories=inventories)
                plan = B.parse(B.read(Path(work["root"]) / "plan.json"))
                prepared.append({"index": index, "group": group, "work": work, "freeze": freeze, "original": original,
                                 "plan": plan, "result": None, "outcome": {}})
                B.need(freeze["selection"] == selection_pin, "paired group froze different selection")
                dispatch = family_dispatch(freeze["config"], group, work, freeze, original, selection_path, home, None, stack)
                prepared[-1]["dispatch"] = dispatch
            leader, follower = prepared
            leader_config, follower_config = (lane["freeze"]["config"] for lane in prepared)
            _, slot, folder = leader["dispatch"]
            _, other_slot, other_folder = follower["dispatch"]
            for lane in prepared:
                require_family_freeze(lane["original"])
            results = execute_guarded(leader_config, slot, B.FAMILY_INTENT, "draw", folder,
                                      sibling=(follower_config, other_slot, other_folder))
            for lane, result in B.strict_zip(prepared, results):
                lane.update(result=result, outcome=result["collector"] or {})
                if lane["outcome"].get("pid") is not None:
                    unstarted.discard(lane["index"])
                errors.extend(lane["outcome"].get("errors", []))
                if result["error"]:
                    errors.append(result["error"])
                errors.extend(result["pairErrors"])
        except failure as exc:
            errors.append(str(exc))
        for lane in prepared:
            try:
                freeze, work, result = (lane[key] for key in ("freeze", "work", "result"))
                require_family_freeze(lane["original"])
                if result is not None:
                    ownership, slot, _ = lane["dispatch"]
                    journal = B.Journal(work, slot["reservation"]["launch"])
                    journal.observe("wrapper", result)
                    family_postcheck(freeze["config"], work, freeze, selection_path, ownership, slot, result, lane["outcome"])
            except failure as exc:
                errors.append(str(exc))
    errors = list(dict.fromkeys(errors))
    success = not errors and len(prepared) == 2
    for lane in prepared:
        try:
            group, work, freeze = (lane[key] for key in ("group", "work", "freeze"))
            journal = B.Journal(work, freeze["reservations"][0]["launch"])
            if errors:
                journal.observe("dispatch-stop", {"reason": errors[0]})
            status, report = close_family_report(group, work, freeze, lane["original"], lane["plan"], journal,
                                                 lane["result"], lane["outcome"], list(errors))
            report_bytes, report_pin = B.file_fact(group / "report/report.json")
            closure = {"index": lane["index"], "status": status, "observed": len(report["prefix"]),
                       "report": report_pin, "seal": None}
            closures.append(closure)
            B.need(report_bytes == B.frame(report), "changed paired group result")
            if status:
                success = False
                errors.extend(report["errors"])
            if status == 0 or Path(report["proofs"]["seal"]).exists():
                closure["seal"] = B.digest_fact(report["proofs"]["seal"])
                check_ordered_seal(closure, protected="protectedComparison" in config)
        except failure as exc:
            success = False
            errors.append(str(exc))
    return (0 if success else 2), closures, unstarted, list(dict.fromkeys(errors))


def ordered_report(config, outer, selection_path, proof, home, offline_hooks, provider, collection):
    ordered = config["ordered"]
    first, count = ordered["first"], ordered["count"]
    group_reports = []
    errors = []
    status = 0
    selection_pin = B.digest_fact(selection_path)
    scheduled, _, _, version = B.ordered_inputs_version(config)
    B.need((collection is not None) == (version == 2), "ordered schedule version changed")
    requested = sum(len(group["states"]) for group in scheduled[first - 1:first - 1 + count])
    observed = 0
    indices = range(first, first + count)
    pending = set(indices)
    pairs = B.DRAW_PAIRS.get(config.get("parallelDrawing"), {})
    followers = {policy.follower for policy in pairs.values()}
    unequal = set()

    def verify_selection():
        B.check_interruption()
        deadline(config, config["deadlineNS"])
        inventories = checked_inputs(config)
        B.need(B.digest_fact(selection_path) == selection_pin and selection_validate(selection_path, config) == proof
               and B.digest_fact(selection_path) == selection_pin, "ordered selection proof changed")
        return inventories

    def verify_closure(closure):
        if closure["seal"] is not None:
            check_ordered_seal(closure, protected="protectedComparison" in config)
        else:
            B.need(closure["status"] != 0 and B.digest_fact(closure["report"]["path"]) == closure["report"],
                   "missing or changed ordered group evidence")

    for index in indices:
        if index in followers:
            continue
        if index in pairs:
            pair_indices = (index, pairs[index].follower)
            status, closures, unstarted, pair_errors = ordered_draw_pair(
                config, outer, pair_indices, selection_path, selection_pin, proof, home, verify_selection)
            pending.difference_update(set(pair_indices) - unstarted)
            group_reports.extend(closures)
            observed += sum(closure["observed"] for closure in closures)
            errors.extend(pair_errors)
            if status:
                break
            continue
        row = collection["rows"][index - first] if collection is not None else None
        report = None
        dispatch = None
        try:
            inventories = verify_selection()
            group = B.private_dir(outer / f"group-{index}")
            B.private_dir(group / "report")
            work, freeze, original_freeze = prepare(dict(config, groupIndex=index), group, B.FAMILY_INTENT,
                                                     selection_path, proof, verified_inventories=inventories)
            if row is not None:
                row["run"] = work["run"]
            B.need(freeze["selection"] == selection_pin, "ordered group froze different selection")
            if row is not None:
                reservation, = freeze["reservations"]
                _, plan = B.family_plan(Path(work["root"]), reservation, freeze["config"])
                item, = plan["items"]
                row["occurrence"] = item["occurrence"]
                dispatch = group / "guards" / reservation["launch"] / "request.json"
            group_status, report = family_report(freeze["config"], group, work, freeze, original_freeze, selection_path,
                                                 home, offline_hooks, provider)
            wrapper = report["wrapper"] or {}
            collector = wrapper.get("collector") or {}
            if row is None:
                status = group_status
                if collector.get("pid") is not None:
                    pending.discard(index)
            else:
                if report["prefix"] == [item["occurrence"]]:
                    row["disposition"] = "captured"
                elif report["started"] is not None:
                    row["disposition"] = "failed"
                elif "diagnostic" not in collector and (wrapper or os.path.lexists(dispatch)):
                    row.update(disposition="failed", uncertain=True)
            observed += len(report["prefix"])
            report_bytes, report_pin = B.file_fact(group / "report/report.json")
            closure = {"index": index, "status": group_status, "observed": len(report["prefix"]),
                       "report": report_pin, "seal": None}
            group_reports.append(closure)
            if row is not None:
                row["report"] = closure["report"]
            B.need(report_bytes == B.frame(report), "changed ordered group result")
            if group_status:
                errors.extend(report["errors"])
            if group_status == 0 or Path(report["proofs"]["seal"]).exists():
                closure["seal"] = B.digest_fact(report["proofs"]["seal"])
                check_ordered_seal(closure, protected="protectedComparison" in config)
            if row is not None:
                if group_status == 0:
                    B.need(row["disposition"] == "captured" and report["planned"] == [item],
                           "independent observation differs from planned singleton")
                    continue
                if (group_status == 1 and closure["seal"] is not None and report["planned"] == [item]
                        and report["started"] == dict(item, theme=row["theme"], prefix=[])
                        and not report["prefix"] and not report["actual"] and not report["errors"] and not report["cleanupLog"]
                        and wrapper.get("wrapperExit") == 0 and wrapper.get("error") is None
                        and collector.get("helperExit") == 1 and collector.get("errors") == []
                        and collector.get("diagnostic", {}).get("unequalSamples") is not None):
                    unequal.add(index)
                    status = 1
                    continue
                status = 2
                if not report["errors"]:
                    errors.append(f"group {index}: independent draw did not close with a verified result")
            if group_status:
                break
        except (B.Invalid, OSError, ValueError, KeyError, Cancelled, subprocess.SubprocessError) as exc:
            errors.append(str(exc))
            if row is not None and report is None and dispatch is not None and os.path.lexists(dispatch):
                row.update(disposition="failed", uncertain=True)
            status = (status or 2) if row is None else 2
            break

    group_reports.sort(key=lambda closure: closure["index"])
    try:
        verify_selection()
        if collection is None:
            for closure in group_reports:
                verify_closure(closure)
            B.need(status != 0 or (not pending and [closure["index"] for closure in group_reports] == list(indices)
                                   and observed == requested), "incomplete ordered range")
        else:
            B.need(status == 2 or (len(group_reports) == count and observed + len(unequal) == requested),
                   "incomplete independent range")
        deadline(config, config["deadlineNS"])
    except (B.Invalid, OSError, ValueError, KeyError, Cancelled, subprocess.SubprocessError) as exc:
        if str(exc) not in errors:
            errors.append(str(exc))
        status = (status or 2) if collection is None else 2
    if collection is not None:
        for closure in group_reports:
            try:
                verify_closure(closure)
            except (B.Invalid, OSError, ValueError, KeyError, Cancelled, subprocess.SubprocessError) as exc:
                if str(exc) not in errors:
                    errors.append(str(exc))
                unequal.discard(closure["index"])
                status = 2
        try:
            deadline(config, config["deadlineNS"])
        except (B.Invalid, Cancelled) as exc:
            if str(exc) not in errors:
                errors.append(str(exc))
            status = 2
        unstarted = []
        unequal_indices = []
        for row in collection["rows"]:
            index = row["index"]
            if row["disposition"] == "unstarted":
                unstarted.append(index)
            elif row["disposition"] == "failed":
                if index in unequal:
                    if not unequal_indices:
                        collection["failureGroups"].append({"code": "unequal-samples", "indices": unequal_indices})
                    unequal_indices.append(index)
                else:
                    collection["failureGroups"].append({"code": "unclassified", "indices": [index]})
    else:
        unstarted = sorted(pending)
    report = {"version": 1, "intent": B.FAMILY_INTENT, "outer": str(outer), "diagnosticOnly": True,
              "requested": {"first": first, "count": count, "draws": requested}, "groups": group_reports,
              "selection": selection_pin, "observed": observed, "unstartedGroups": unstarted,
              "status": status, "errors": errors, "committed": 0, "publication": {"state": "absent", "path": None}}
    if collection is not None:
        report.update(collection)
    report_path = outer / "report/report.json"
    try:
        B.write(report_path, B.frame(report))
        B.need(B.read(report_path) == B.frame(report), "ordered diagnostic report changed at closure")
    except (B.Invalid, OSError, ValueError) as exc:
        if collection is None:
            raise
        errors.append(str(exc))
        status = report["status"] = 2
    return status, report


def plan_families(log, out, full, explicit, independent=False, *, batch_limit=None):
    records = [line[len("ORDERED-CATALOG "):].encode() for line in B.lines(B.read(log))
               if line.startswith("ORDERED-CATALOG ")]
    B.need(len(records) == 1, "expected one ordered catalog export")
    raw, = records
    catalog, indexed = B.ordered_catalog(raw)
    if batch_limit is not None:
        B.need(batch_limit == 12 and explicit and not full and not independent and catalog["limit"] == 3,
               "batch limit 12 requires explicit grouped input from a catalog with limit 3")
        raw = B.frame(dict(catalog, limit=12))[:-1]
        catalog, indexed = B.ordered_catalog(raw)
    groups = []
    if full:
        for theme in ("dark", "light"):
            states = [row["state"] for row in catalog[theme]]
            limit = 1 if independent else catalog["limit"]
            groups.extend({"theme": theme, "states": states[i:i + limit]} for i in range(0, len(states), limit))
    else:
        for group in explicit:
            states = group.split(",")
            theme = indexed.get(states[0].encode(), (None,))[0]
            groups.append({"theme": theme, "states": states})
    schedule = B.frame({"version": 2 if independent else 1, "catalogSHA": B.sha(raw), "groups": groups})
    B.ordered_schedule(schedule, catalog, indexed, B.sha(raw))
    B.need(str(out).startswith("/private/tmp/"), "ordered output must be under canonical /private/tmp")
    B.directory_fact(out.parent, private=True)
    B.private_dir(out)
    B.write(out / "catalog.json", raw)
    B.write(out / "schedule.json", schedule)
    print(f"catalog dark={len(catalog['dark'])} light={len(catalog['light'])} sha256={B.sha(raw)}")
    print(f"schedule groups={len(groups)} draws={sum(len(group['states']) for group in groups)} sha256={B.sha(schedule)}")
    return 0


def main(args):
    parser = argparse.ArgumentParser(allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True)
    rehearsal = commands.add_parser("rehearse", allow_abbrev=False)
    rehearsal.add_argument("--scratch", required=True, type=Path)
    rehearsal.add_argument("--check", required=True, type=Path)
    family_rehearsal = commands.add_parser("rehearse-families", allow_abbrev=False)
    family_rehearsal.add_argument("--scratch", required=True, type=Path)
    ordered_rehearsal = commands.add_parser("rehearse-ordered", allow_abbrev=False)
    ordered_rehearsal.add_argument("--catalog", required=True, type=Path)
    ordered_rehearsal.add_argument("--schedule", required=True, type=Path)
    ordered_rehearsal.add_argument("--scratch", required=True, type=Path)
    planner = commands.add_parser("plan-families", allow_abbrev=False)
    planner.add_argument("--catalog-log", required=True, type=Path)
    planner.add_argument("--out", required=True, type=Path)
    planner.add_argument("--independent", action="store_true")
    planner.add_argument("--batch-limit", type=int, choices=(12,))
    grouping = planner.add_mutually_exclusive_group(required=True)
    grouping.add_argument("--full", action="store_true")
    grouping.add_argument("--group", action="append")
    live = commands.add_parser("run", allow_abbrev=False)
    live.add_argument("--intent", choices=("wv3", "coordinator", B.FAMILY_INTENT), required=True)
    live.add_argument("--inputs", required=True)
    live.add_argument("--scratch", required=True, type=Path)
    try:
        install_signals()
        if len(args) == 3 and args[0] == "_collect":
            with contextlib.ExitStack() as lifetime:
                return guarded_entry(args[1], args[2], lifetime=lifetime)
        options = parser.parse_args(args)
        if options.command == "rehearse":
            B.clean_entry(False)
            return local("snapshot_engine_rehearsal").rehearse(options.scratch, options.check, sys.modules[__name__])
        if options.command == "rehearse-families":
            B.clean_entry(False)
            return local("snapshot_engine_rehearsal").rehearse_families(options.scratch, sys.modules[__name__])
        if options.command == "rehearse-ordered":
            B.clean_entry(False)
            return local("snapshot_engine_rehearsal").rehearse_ordered(
                options.catalog, options.schedule, options.scratch, sys.modules[__name__])
        if options.command == "plan-families":
            B.clean_entry(False)
            return plan_families(options.catalog_log, options.out, options.full, options.group, options.independent,
                                 batch_limit=options.batch_limit)
        with contextlib.ExitStack() as lifetime:
            config, intents = live_config(options.inputs, lifetime=lifetime)
            B.need(options.intent in intents, "requested intent is not independently approved")
            code, report = run(config, options.scratch, options.intent)
        sys.stdout.buffer.write(B.frame(report))
        sys.stdout.buffer.flush()
        return code
    except (B.Invalid, ValueError, OSError, Cancelled, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

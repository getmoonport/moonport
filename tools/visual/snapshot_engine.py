"""Guarded collection for the ordered offscreen snapshot suite."""

from collections import deque
from concurrent.futures import ThreadPoolExecutor
import contextlib
import importlib.util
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
SELECTION_LIMIT_NS = 300_000_000_000


def has_positive_power(log):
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


def read_inventory(membership, path, rig, *, parallel=False):
    data = B.read(path, empty=False)
    rows = [line.split("\t") for line in B.lines(data)]
    B.need(all(len(row) == 2 and re.fullmatch(r"[0-9a-f]{64}", row[0]) for row in rows), "malformed inventory")
    listed = [row[1] for row in rows]
    B.need(listed == sorted(set(listed), key=str.encode) and set(listed) == membership, "changed inventory membership")
    def verify(row):
        digest, relative = row
        fact = B.digest_fact(rig / relative, empty=True)
        B.need(fact["sha256"] == digest, "changed inventory file " + relative)

    if parallel:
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


def memberships(rig):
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


def checked_inputs(config, *, parallel_references=True, derive_references=False):
    if derive_references:
        B.need("references" not in config, "initial references already supplied")
    rig = Path(config["cwd"])
    with B.directory(rig):
        pass
    for path, binding in config["pins"].items():
        actual = B.digest_fact(path)
        B.need(actual == binding, "changed input pin " + path)
    B.need(config["version"] == 2 and config.get("offline") is False and config.get("familyDiagnostic") is True
           and config["selection"] == {"mode": "fresh", "proof": None}
           and not {"parallelDrawing", "drawHelperRoot", "protectedComparison"}.intersection(config),
           "ordered inputs outside fresh serial family authority")
    B.need(B.digest_fact(config["inputPath"], empty=True)["sha256"] == config["inputSHA"]
           and B.digest_fact(config["approval"]["path"], empty=True)["sha256"] == config["approval"]["sha256"],
           "changed ordered input or approval")
    *_, version = B.ordered_inputs_version(config)
    B.need(version == 1, "unsupported ordered schedule version")
    lib = Path(config["bundle"])
    B.need(strictly_below(lib, rig) and config["bundleSHA"] == config["pins"][str(lib)]["sha256"],
           "unapproved bundle executable pin")
    bundle_root = Path(config["bundleRoot"])
    B.need(strictly_below(bundle_root, rig) and bundle_root.suffix == ".xctest" and lib.parent == bundle_root / "Contents/MacOS",
           "unapproved test bundle location or executable")
    actual_bundle = {str(path) for path in walk_files(bundle_root)}
    B.need(actual_bundle == {p for p in config["pins"] if strictly_below(p, bundle_root)}, "bundle contents differ from review")
    sources, references = memberships(rig)
    source = read_inventory(sources, config["inventories"]["source"], rig)
    refs = read_inventory(references, config["inventories"]["references"], rig, parallel=parallel_references)
    env = B.read(config["inventories"]["environment"], empty=False)
    entries = [line.split("\t") for line in B.lines(env)]
    B.need(all(len(row) == 2 and all(row) for row in entries) and [row[0] for row in entries] == B.ENV_KEYS,
           "wrong frozen environment inventory")
    values = dict(entries)
    process = B.ordered_draw_process(config)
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


def live_config(path, guarded_child=False):
    path = Path(path)
    B.need(os.environ.get("MACDASH_LIVE") == "1" and path.is_absolute(), "requires MACDASH_LIVE=1 and absolute inputs")
    B.clean_entry(True, guarded=guarded_child)
    input_bytes = B.read(path)
    raw = B.parse(input_bytes)
    version = raw.get("version")
    B.fields(raw, "version cwd helper bundleRoot bundle comparator python inventories pins environment comparisonEnvironment "
             "guard selection approval sharedHome ordered")
    B.need(type(version) is int and version == 2 and
           (raw["guard"]["cwd"] if guarded_child else raw["cwd"]) == str(Path.cwd()),
           "wrong live input version or rig cwd")
    B.fields(raw["approval"], "path sha256")
    approval = B.read(raw["approval"]["path"], empty=False)
    B.need(B.sha(approval) == raw["approval"]["sha256"], "changed independent approval")
    authority = B.parse(approval)
    B.fields(authority, "version inputSHA intents")
    B.need(authority["version"] == 1 and authority["inputSHA"] == B.sha(B.frame({k: v for k, v in raw.items() if k != "approval"}))
           and authority["intents"] == [B.FAMILY_INTENT],
           "approval is incompatible with inputs and intent")
    config = dict(raw, offline=False, inputPath=str(path), inputSHA=B.sha(input_bytes), familyDiagnostic=True)
    B.need(not any(key.startswith(("ENGINE_REHEARSAL_", "MACDASH_")) and key != "MACDASH_LIVE"
                   for key in os.environ), "inherited controls on live family admission")
    B.fields(raw["inventories"], "source references environment")
    required = {raw[key] for key in ("helper", "bundle", "comparator", "python")} | set(raw["inventories"].values())
    required.update(str(HERE / filename) for filename in (
        "snapshot_engine.py", "snapshot_engine_bench.py", "snapshot_engine_coordinator.py",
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
    B.need(raw["selection"]["proof"] is None, "fresh selection requires an empty proof")
    require_family_selection_deadline(raw["selection"]["mode"], config["deadlineNS"])
    checked_inputs(config, derive_references=True)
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
    source_sha, refs_sha, env_sha = (config["pins"][config["inventories"][name]]["sha256"]
                                     for name in ("source", "references", "environment"))
    return context_tsv(config, run, source_sha, refs_sha, env_sha)


def deadline(config, deadline_ns):
    limit = B.remaining(deadline_ns / 1_000_000_000)
    wall = config["guard"]["deadlineEpoch"] - time.time()
    B.need(wall > 0, "approved wall deadline reached")
    return min(wall, limit)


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


def guarded(config, job, paths):
    preflight, wrapper, request, outcome = (paths[name] for name in ("preflight", "wrapper", "request", "outcome"))
    body = B.frame(job)
    B.write(request, body)
    command = [config["python"], "-IB", str(__file__), "_collect", str(request), B.sha(body)]
    guard = config["guard"]
    pinned_commands(config, guard)
    argv = [*guard["lock"], "run", "--purpose", B.LOCK_PURPOSE, "--",
            *guard["power"], *guard["locked"], "child", str(preflight), *command]
    seconds = int(deadline(config, job["work"]["deadlineNS"]))
    B.need(seconds > 0, "insufficient time for guarded execution")
    argv = [*guard["watchdog"], str(seconds), *argv]
    with wrapper.open("xb", buffering=0) as log:
        with B.owned_transition():
            B.check_interruption()
            B.clean_entry(True)
            env = family_guard_environment(config, job["work"])
            proc = subprocess.Popen(argv, cwd=guard["cwd"], stdin=subprocess.DEVNULL, stdout=log,
                                    stderr=subprocess.STDOUT, start_new_session=True, env=env)
        result = {"argv": argv, "wrapperPID": proc.pid, "wrapperExit": None, "error": None,
                  "preflight": str(preflight), "wrapperLog": str(wrapper), "collector": None}
        try:
            B.check_interruption()
            allowance = deadline(config, job["work"]["deadlineNS"])
            result["wrapperExit"] = B.finish_group(proc, B.deadline_now() + allowance)
        except (Cancelled, B.Invalid, subprocess.TimeoutExpired) as exc:
            result["error"] = str(exc) or "wrapper deadline reached"
            with B.owned_transition():
                try:
                    B.stop_group(proc)
                except (B.Invalid, OSError, subprocess.SubprocessError) as cleanup:
                    result["error"] += "; " + str(cleanup)
                result["wrapperExit"] = proc.returncode
    if outcome.exists():
        result["collector"] = B.parse(B.read(outcome))
    if result["wrapperExit"] != 0:
        result["error"] = result["error"] or "guard or wrapper returned " + B.status(result["wrapperExit"])
    elif result["error"] is None:
        try:
            B.guard_log(preflight, config)
            B.need(has_positive_power(B.read(wrapper)), "unverified wrapper power approval")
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


def execute_guarded(config, work, intent, task, folder):
    checked_inputs(config)
    job, paths = guarded_job(config, work, intent, task, folder)
    result = guarded(config, job, paths)
    B.write(folder / "wrapper-result.json", B.frame(result))
    return result


def live_child_config(job, path):
    supplied = job["config"]
    B.need(supplied.get("offline") is False, "offline request refused at live collector entry")
    B.need(os.environ.get("MACDASH_LIVE") == "1", "guarded child outside live opt-in")
    B.need(os.environ.get("MAC_LOCK_OWNER"), "guarded child outside approved lock")
    config, intents = live_config(supplied["inputPath"], guarded_child=True)
    B.require_live_lock(config)
    work, task, intent = (job[key] for key in ("work", "task", "intent"))
    folder = Path(path).parent
    verify_family_guard_environment(config, work, dict(os.environ))
    B.need(has_positive_power(B.read(folder / "wrapper.log", empty=False)), "unverified wrapper power approval before spawn")
    if task == "draw":
        B.need(intent in intents and folder.parent.parent == Path(work["root"]).parent, "unapproved draw intent or work folder")
        raw_freeze, _ = B.file_fact(Path(work["observation"]) / "freeze.json")
        freeze = B.parse(raw_freeze)
        proof = selection_validate(freeze["selection"]["path"], config)
        config = dict(config, fullID=proof["fullID"], selector=proof["selector"])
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
        plan = B.read(Path(freeze["root"]) / "plan.json")
        reservation = work["reservation"]
        B.need(freeze["config"] == config and freeze["intent"] == intent and reservation in freeze["reservations"] and
               reservation["planSHA"] == freeze["planSHA"] == B.sha(plan) and folder.name == reservation["launch"] and
               work == {"root": freeze["root"], "observation": freeze["observation"], "run": freeze["run"],
                        "deadlineNS": config["deadlineNS"], "reservation": reservation}, "draw request differs from frozen authority")
        B.need(freeze["reservations"] == [reservation], "family diagnostic reservation set differs")
        B.family_plan(Path(work["root"]), reservation, config)
    else:
        B.need(intent == "selection" and task in B.SELECTION_ORDER and config["selection"]["mode"] == "fresh" and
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


def read_guarded_job(path, expected_sha):
    request = B.read(path)
    B.need(B.sha(request) == expected_sha, "guarded collector request differs from reservation")
    job = B.parse(request)
    B.fields(job, "version config work intent task preflight outcome")
    B.need(job["version"] == 1 and Path(path).name == "request.json" and
           job["preflight"] == str(Path(path).with_name("preflight.log")) and
           job["outcome"] == str(Path(path).with_name("outcome.json")), "wrong guarded request")
    return job


def guarded_entry(path, expected_sha):
    job = read_guarded_job(path, expected_sha)
    config = live_child_config(job, path)
    work = job["work"]
    deadline(config, work["deadlineNS"])
    try:
        with shared_home(config, (work["root"],)) as home:
            family = job["intent"] == B.FAMILY_INTENT
            authority = B.LaunchAuthority(config, work, job["task"], home, family)
            if job["task"] in B.SELECTION_ORDER:
                outcome = B.launch_selection(work, job["task"], config, job["preflight"], authority)
            else:
                outcome = B.launch_draw(work, work["reservation"], config, job["preflight"], authority, family=True)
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
    driver = Path(__file__)
    transport = HERE / "snapshot_engine_bench.py"
    ordered = config["ordered"]
    binding = {"cwd": config["cwd"], "helper": config["pins"][config["helper"]], "bundle": config["pins"][config["bundle"]],
            "source": config["pins"][config["inventories"]["source"]], "environment": config["pins"][config["inventories"]["environment"]],
            "environmentVector": config["environment"], "sharedHome": config["sharedHome"], "driver": B.digest_fact(driver),
            "bundleMembers": {path: fact for path, fact in config["pins"].items()
                              if strictly_below(path, config["bundleRoot"])},
            "transport": B.digest_fact(transport),
            "guard": {key: value for key, value in config["guard"].items() if key not in ("deadlineEpoch", "deadlineNS", "selectionDeadlineNS", "day")},
            "guardPins": { path: config["pins"][path] for path in
                           [arg for command in ("lock", "power", "locked", "watchdog")
                            for arg in config["guard"].get(command, []) if arg in config["pins"]]
                           + [config["guard"]["preflight"]] },
            "pins": list(B.PINS),
            "ordered": {"inputSHA": config["inputSHA"], "first": ordered["first"], "count": ordered["count"],
                        **{key: config["pins"][ordered[key]] for key in ("catalog", "schedule")}}}
    return binding


def selection_validate(proof_path, config):
    proof = B.parse(B.read(proof_path))
    B.fields(proof, "version candidate cases files fullID listingSHA selector")
    B.need(proof["version"] == 1 and proof["candidate"] == candidate_binding(config) and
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
        B.need("protectedComparison" not in case_config, "selection case protection mode changed")
        B.need(candidate_binding(case_config) == proof["candidate"], "selection case inputs changed")
        B.guard_log(folder / "preflight.log", case_config)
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
    return min(config["deadlineNS"], now_ns + SELECTION_LIMIT_NS, config["guard"]["selectionDeadlineNS"])


def selection(config, outer):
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
        result = execute_guarded(case_config, work, "selection", case, folder)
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
    B.need(intent == B.FAMILY_INTENT, "unsupported snapshot draw intent")
    group, _, _ = B.ordered_group(config)
    root = B.private_dir(outer / "root")
    observation = B.private_dir(outer / "observation")
    B.private_dir(root / "guards")
    run, launch, generation = B.ident(), B.ident(), B.ident()
    inventories = launch_context(config, run, verified_inventories)
    for name, raw in inventories.items():
        B.write(root / name, raw)
    context = B.sha(inventories["context.tsv"])
    home, temp, out = (B.directory_fact(B.private_dir(root / name), private=True)
                       for name in ("worker-home", "worker-temp", "worker"))
    reservation = {"version": 1, "run": run, "launch": launch, "role": "worker",
                   "state": None, "side": None, "home": home, "temp": temp, "out": out}
    plan = {"version": 1, "run": run, "context": context,
            "request": B.FAMILY_REQUEST, "selector": proof["selector"],
            "launch": launch, "slot": 1, "generation": generation, "attempt": 1, "theme": group["theme"], "batch": 1,
            "home": home["path"], "out": out["path"],
            "items": [{"ordinal": index, "occurrence": B.ident(), "state": state}
                      for index, state in enumerate(group["states"], 1)],
            "controls": []}
    plan_bytes = B.frame(plan)
    plan_sha = B.sha(plan_bytes)
    B.write(root / "plan.json", plan_bytes)
    reservation["planSHA"] = plan_sha
    B.write(observation / (launch + ".reservation.json"), B.frame(reservation))
    B.write(observation / (launch + ".receipts.jsonl"), b"")
    work = {"root": str(root), "observation": str(observation), "run": run,
            "deadlineNS": config["deadlineNS"]}
    for directory, name in ((observation, "journal.jsonl"), (root, "witness.jsonl"), (root, "channel.jsonl")):
        B.write(directory / name, b"")
    config = dict(config, fullID=proof["fullID"], selector=proof["selector"])
    freeze = {"version": 1, "run": run, "intent": intent, "context": context, "planSHA": plan_sha,
              "selection": B.digest_fact(selection_path), "config": config, "reservations": [reservation],
              "root": str(root), "observation": str(observation), "outer": str(outer),
              "originalInputs": [B.digest_fact(root / name) for name in (*inventories, "plan.json")]}
    original_freeze = create_family_freeze(observation / "freeze.json", B.frame(freeze))
    journal = B.Journal(work, launch)
    journal.observe("reservation-frozen", reservation)
    journal.witness("reserve", {"state": None, "side": None, "planSHA": plan_sha, "home": home["path"], "out": out["path"]})
    return work, freeze, original_freeze


def raw_seal(freeze, work, collection_errors):
    root = Path(freeze["root"])
    observation = Path(freeze["observation"])
    errors = []
    files = []
    directories = []
    for top in (root, observation):
        for directory, children, leaves in os.walk(top, followlinks=False):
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
            "directories": directories, "errors": errors, "collectionErrors": collection_errors, "readers": None}


def family_dispatch(config, outer, work, freeze, original_freeze, selection_path, home, stack):
    root = Path(work["root"])
    reservation, = freeze["reservations"]
    B.check_reservation(reservation, stack, expect_empty=True)
    B.family_plan(root, reservation, config)
    B.need(B.digest_fact(selection_path) == freeze["selection"], "family selection proof changed before dispatch")
    selection_validate(selection_path, config)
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
    B.need(offline_hooks is None and provider is None, "unsupported offline snapshot collection")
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
                                                      home, stack)
            try:
                result = execute_guarded(config, slot, B.FAMILY_INTENT, "draw", folder)
                journal = B.Journal(work, reservation["launch"])
                journal.observe("wrapper", result)
                outcome = result["collector"] or {}
                if result["error"] is not None:
                    errors.append(result["error"])
                errors.extend(outcome.get("errors", []))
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
    B.need(not protected, "unsupported protected snapshot seal")
    report, seal = (closure[key] for key in ("report", "seal"))
    B.need(B.digest_fact(report["path"]) == report, "changed ordered group report or seal")
    seal_bytes, seal_pin = B.file_fact(seal["path"])
    B.need(seal_pin == seal, "changed ordered group report or seal")
    evidence = B.parse(seal_bytes)
    for pin in evidence["files"]:
        B.need(B.digest_fact(pin["path"], empty=True) == pin, "changed sealed group file " + pin["path"])
    for binding in evidence["directories"]:
        B.need(B.directory_fact(binding["path"]) == binding, "changed sealed group directory " + binding["path"])


def main(args):
    try:
        B.need(len(args) == 3 and args[0] == "_collect", "expected guarded snapshot collector request")
        install_signals()
        return guarded_entry(args[1], args[2])
    except (B.Invalid, ValueError, OSError, Cancelled, subprocess.SubprocessError) as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

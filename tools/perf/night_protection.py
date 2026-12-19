"""Record and recheck protection for gate and standing result directories."""

import argparse
from contextlib import contextmanager, ExitStack
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import stat
import sys
import uuid


REGISTRY = ".night-protection.json"
RIGS = {
    "mtaudit": ("verdict.txt", "manifest.tsv"),
    "leakcheck": ("summary.md", "samples.csv"),
    "dwaudit": ("summary.md", "samples.csv"),
}
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
REGULAR = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
STAMP = re.compile(r"(?:[0-9]{8}-[0-9]{6}|night-[0-9]{8}(?:-[0-9]{6})?)")
SAFE_NAME = re.compile(r"[A-Za-z0-9_.-]{1,40}")
GATE_KIND = re.compile(r"gate:(?:direct|scheduled):(?:full|partial):[A-Z0-9a-z,-]+")
STATES = {"RUNNING", "PENDING_REVIEW", "REVIEWED", "KEEP"}
RESULT_FIELDS = {
    "id", "path", "device", "inode", "night", "kind", "state", "outcome",
    "comparable", "completion", "review", "comparison",
}


class ProtectionError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise ProtectionError(message)


def nonblank(value):
    return isinstance(value, str) and bool(value.strip())


def is_text(value):
    return nonblank(value) and not any(
        ord(char) < 32 or 127 <= ord(char) <= 159 for char in value)


def absolute(path):
    value = os.fspath(path)
    require(is_text(value) and ".." not in Path(value).parts, "unsafe path")
    return Path("/" + os.path.abspath(value).lstrip("/"))


@contextmanager
def directory(path, *, parent=None, create=False, device=None):
    """Walk the path using directory descriptors without following links."""
    path = Path(path)
    fd = os.open("/", DIRECTORY) if parent is None else os.dup(parent)
    try:
        parts = path.parts[1:] if parent is None else path.parts
        for name in parts:
            require(name not in {"/", ".."}, "unsafe directory component")
            if create:
                try:
                    os.mkdir(name, dir_fd=fd)
                except FileExistsError:
                    pass
            next_fd = os.open(name, DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = next_fd
            if device is not None:
                require(os.fstat(fd).st_dev == device, f"{name}: crosses a mount boundary")
        yield fd
    finally:
        os.close(fd)


def identity(info):
    return info.st_dev, info.st_ino


def stamp(info):
    return (*identity(info), info.st_size, info.st_mtime_ns, info.st_ctime_ns)


@contextmanager
def regular(parent, name):
    fd = os.open(name, REGULAR, dir_fd=parent)
    with os.fdopen(fd, "rb") as stream:
        before = os.fstat(stream.fileno())
        require(stat.S_ISREG(before.st_mode), f"{name}: expected a regular file")
        yield stream, before
        after = os.stat(name, dir_fd=parent, follow_symlinks=False)
        require(stamp(before) == stamp(after), f"{name}: changed during read")


def write_atomic(parent, name, content):
    temp = f".night-protection-{uuid.uuid4().hex}.tmp"
    fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, name, src_dir_fd=parent, dst_dir_fd=parent)
    finally:
        try:
            os.unlink(temp, dir_fd=parent)
        except FileNotFoundError:
            pass


def is_number(value, minimum=0):
    return type(value) is int and value >= minimum


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON key {key}")
        result[key] = value
    return result


def comparison_names(kind):
    family = kind.split(":", 1)[0]
    if family == "gate":
        require(GATE_KIND.fullmatch(kind), "invalid gate kind")
        return ("summary.tsv",)
    require(family in RIGS, "unknown result kind")
    return RIGS[family]


def valid_comparison_outcome(kind, outcome):
    if kind.startswith("gate:"):
        return kind.split(":")[2] == "full" and outcome in (0, 1)
    return outcome == 0


def reserved(path, out, nights):
    relative = path.relative_to(out)
    top = relative.parts[0]
    return (top in {REGISTRY, *(name + ".noindex" for name in RIGS)}
            or top.startswith(".night-protection-") or STAMP.fullmatch(top)
            or any(path == night or path in night.parents or night in path.parents
                   for night in nights))


def valid_result_path(path, out, night, kind):
    parts = path.relative_to(out).parts
    family = kind.split(":", 1)[0]
    if family in RIGS:
        return len(parts) == 2 and parts[0] == family + ".noindex"
    if len(parts) != 1 or path.name in {REGISTRY, *(name + ".noindex" for name in RIGS)}:
        return False
    return not path.name.startswith(".night-protection") and not any(
        path == root or path in root.parents or root in path.parents
        for root in (night, out / "night.noindex"))


def validate_registry(data, out):
    require(isinstance(data, dict) and set(data) == {"version", "revision", "runs"}
            and type(data["version"]) is int and data["version"] == 1
            and is_number(data["revision"]) and isinstance(data["runs"], list),
            "invalid protection registry")
    ids, locations, dirs, completions = set(), set(), set(), set()
    for run in data["runs"]:
        require(isinstance(run, dict) and set(run) == RESULT_FIELDS, "invalid run record")
        run_id, path, night, kind = (run[key] for key in ("id", "path", "night", "kind"))
        require(isinstance(run_id, str) and re.fullmatch("[a-f0-9]{32}", run_id)
                and is_text(path) and not Path(path).is_absolute() and ".." not in Path(path).parts
                and str(Path(path)) == path and path != "."
                and is_text(night) and str(absolute(night)) == night
                and is_text(kind), "invalid run identity")
        require(valid_result_path(out / path, out, Path(night), kind), "invalid run path")
        names = comparison_names(kind)
        require(is_number(run["device"]) and is_number(run["inode"], 1),
                "invalid directory identity")
        ident = run["device"], run["inode"]
        require(run_id not in ids and path not in locations and ident not in dirs,
                "duplicate run ownership")
        ids.add(run_id)
        locations.add(path)
        dirs.add(ident)
        state, outcome, comparable, completion, review, comparison = (
            run[key] for key in ("state", "outcome", "comparable", "completion",
                                 "review", "comparison"))
        require(isinstance(state, str) and state in STATES and type(comparable) is bool
                and isinstance(comparison, dict), "invalid protection state")
        if state == "RUNNING":
            require(outcome is None and completion is None and not comparable and review is None,
                    "invalid running record")
        else:
            require(is_number(outcome) and outcome <= 255 and is_number(completion, 1)
                    and completion <= data["revision"] and completion not in completions,
                    "invalid completion")
            completions.add(completion)
            require((state != "REVIEWED" or review is not None)
                    and (state != "PENDING_REVIEW" or review is None), "invalid review state")
        if review is not None:
            require(isinstance(review, dict) and set(review) == {"conclusion", "block"}
                    and all(nonblank(value) for value in review.values()), "invalid review")
        require(set(comparison) == (set(names) if comparable else set())
                and all(isinstance(value, list) and len(value) == 6
                        and all(type(part) is int for part in value[:5])
                        and isinstance(value[5], str) and re.fullmatch("[a-f0-9]{64}", value[5])
                        for value in comparison.values()), "invalid comparison evidence")
        require(not comparable or valid_comparison_outcome(kind, outcome), "invalid comparison outcome")


@contextmanager
def locked(out, night, *, create=False):
    out, night = absolute(out), absolute(night)
    require(night != out and night not in out.parents, "night root overlaps out root")
    with directory(out, create=create) as parent:
        try:
            fcntl.flock(parent, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise ProtectionError("protection registry is busy") from exc
        try:
            os.stat(REGISTRY, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            data = {"version": 1, "revision": 0, "runs": []}
        else:
            with regular(parent, REGISTRY) as (stream, _):
                data = json.load(stream, object_pairs_hook=unique_object)
        validate_registry(data, out)
        yield out, night, parent, data


def persist(parent, data):
    write_atomic(parent, REGISTRY, (json.dumps(data, sort_keys=True) + "\n").encode())


def comparison_files(parent, kind):
    evidence = {}
    for name in comparison_names(kind):
        with regular(parent, name) as (stream, info):
            require(info.st_size > 0, f"{name}: empty comparison evidence")
            digest = hashlib.sha256()
            for chunk in iter(lambda: stream.read(128 * 1024), b""):
                digest.update(chunk)
            evidence[name] = [*stamp(info), digest.hexdigest()]
    return evidence


def same_directory(fd, run):
    return identity(os.fstat(fd)) == (run["device"], run["inode"])


def overlaps_at(parent, path, protected):
    """Compare the common prefix using actual entries for differently spelled names."""
    common = min(len(path.parts), len(protected.parts))
    fd = os.dup(parent)
    try:
        for index, (name, reserved_name) in enumerate(zip(path.parts, protected.parts), 1):
            try:
                if name != reserved_name:
                    entry = os.stat(name, dir_fd=fd, follow_symlinks=False)
                    reserved_entry = os.stat(reserved_name, dir_fd=fd, follow_symlinks=False)
                    if identity(entry) != identity(reserved_entry):
                        return False
                if index == common:
                    return True
                next_fd = os.open(name, DIRECTORY, dir_fd=fd)
            except FileNotFoundError:
                return False
            os.close(fd)
            fd = next_fd
        return True
    finally:
        os.close(fd)


def validate_reuse(parent, device):
    before = os.fstat(parent)
    for name in os.listdir(parent):
        entry = os.stat(name, dir_fd=parent, follow_symlinks=False)
        require(entry.st_dev == device, f"{name}: crosses a mount boundary")
        if stat.S_ISDIR(entry.st_mode):
            with directory(name, parent=parent, device=device) as child:
                require(stamp(os.fstat(child)) == stamp(entry), f"{name}: changed during reuse check")
                validate_reuse(child, device)
            after = os.stat(name, dir_fd=parent, follow_symlinks=False)
            require(stamp(after) == stamp(entry), f"{name}: changed during reuse check")
        else:
            require(stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1,
                    f"{name}: unsafe entry in reused result directory")
    require(stamp(os.fstat(parent)) == stamp(before), "result directory changed during reuse check")


def begin(out, night, path, kind):
    path = absolute(path)
    requested_out, requested_night = absolute(out), absolute(night)
    require(requested_out in path.parents and is_text(kind), "invalid result path or kind")
    comparison_names(kind)
    with locked(out, night, create=True) as (out, night, parent, data):
        relative = path.relative_to(out)
        for run in data["runs"]:
            recorded = out / run["path"]
            require(not (path == recorded or path in recorded.parents or recorded in path.parents),
                    "result overlaps a registered directory")
        nights = {requested_night, out / "night.noindex", *(Path(run["night"]) for run in data["runs"])}
        if kind.startswith("gate:direct:") and not reserved(path, out, nights):
            protected = [Path(run["path"]) for run in data["runs"]]
            protected.extend(Path(name) for name in (REGISTRY, *(rig + ".noindex" for rig in RIGS)))
            top_lower = relative.parts[0].lower()
            if STAMP.fullmatch(top_lower) or top_lower.startswith(".night-protection-"):
                protected.append(Path(top_lower))
            with directory("/") as root:
                for night_root in nights:
                    if overlaps_at(root, out.relative_to("/"), night_root.relative_to("/")):
                        require(len(night_root.parts) > len(out.parts), "night root overlaps out root")
                        protected.append(Path(*night_root.parts[len(out.parts):]))
            require(not any(overlaps_at(parent, relative, item) for item in protected),
                    "result overlaps a protected path")
            device = os.fstat(parent).st_dev
            with directory(relative, parent=parent, create=True, device=device) as result:
                validate_reuse(result, device)
            return "unmanaged"
        require(valid_result_path(path, out, night, kind)
                and not any(path == root or path in root.parents or root in path.parents for root in nights),
                "result overlaps reserved scheduler state")
        with directory(relative.parent, parent=parent, create=True) as container:
            os.mkdir(relative.name, dir_fd=container)
            with directory(relative.name, parent=container) as result:
                device, inode = identity(os.fstat(result))
        run_id = uuid.uuid4().hex
        data["runs"].append({
            "id": run_id, "path": str(relative), "device": device, "inode": inode,
            "night": str(night), "kind": kind, "state": "RUNNING", "outcome": None,
            "comparable": False, "completion": None, "review": None, "comparison": {},
        })
        data["revision"] += 1
        validate_registry(data, out)
        persist(parent, data)
        return run_id


def find_run(data, night, run_id):
    for run in data["runs"]:
        if run["id"] == run_id:
            require(run["night"] == str(night), "wrong night root for run")
            return run
    raise ProtectionError("unknown run ID")


def row(data, run, reasons=(), candidate=False):
    return {key: run.get(key) for key in ("id", "path", "kind", "state", "outcome")} | {
        "revision": data["revision"], "block": (run.get("review") or {}).get("block"),
        "conclusion": (run.get("review") or {}).get("conclusion"),
        "reasons": list(reasons), "candidate": candidate,
    }


def finish(out, night, run_id, outcome, comparable):
    require(is_number(outcome) and outcome <= 255 and type(comparable) is bool,
            "invalid exit outcome or comparable flag")
    with locked(out, night) as (out, night, parent, data):
        run = find_run(data, night, run_id)
        require(run["state"] == "RUNNING", "run has already finished")
        require(not comparable or valid_comparison_outcome(run["kind"], outcome),
                "invalid comparable outcome")
        evidence = {}
        with directory(run["path"], parent=parent) as fd:
            require(same_directory(fd, run), "result directory identity changed")
            if comparable:
                evidence = comparison_files(fd, run["kind"])
        data["revision"] += 1
        run.update(state="PENDING_REVIEW", outcome=outcome, comparable=comparable,
                   completion=data["revision"], comparison=evidence)
        persist(parent, data)
        return row(data, run, ("pending review",))


def update_review(out, night, run_id, revision, review=None):
    with locked(out, night) as (out, night, parent, data):
        require(is_number(revision) and revision == data["revision"], "stale registry revision")
        run = find_run(data, night, run_id)
        with directory(run["path"], parent=parent) as fd:
            require(same_directory(fd, run), "result directory identity changed")
            if review is None:
                require(run["state"] in {"PENDING_REVIEW", "REVIEWED"}, "run cannot be pinned")
                run["state"] = "KEEP"
            else:
                require(run["state"] == "PENDING_REVIEW", "run cannot be reviewed")
                require(all(nonblank(value) for value in review.values()),
                        "review requires a conclusion and block")
                run.update(state="REVIEWED", review=review)
            data["revision"] += 1
            persist(parent, data)
        if review is None:
            return row(data, run, ("permanent keep",))
        return row(data, run, ("fresh inventory required",))


def matches(root, path):
    return root == path or root in path.parents


def reference_paths(line):
    """Find absolute literal and shell-quoted paths without executing job text."""
    fields = [line]
    if line.startswith("cmd: "):
        fields.extend(shlex.split(line[5:], comments=False, posix=True))
    # Retain the whole text for names containing unquoted spaces. Other prefixes
    # catch a path before another shell word or a delimiter such as a quote.
    boundary = r"""[\s"'=:,;()[\]{}<>|&@]"""
    for field in fields:
        for start in re.finditer(r"(^|" + boundary + r")(?=/)", field):
            tail = field[start.end():]
            yield Path(tail)
            for match in re.finditer(boundary, tail):
                if match.start() > 1:
                    yield Path(tail[:match.start()])


def physical_path(path):
    """Follow aliases even when their target or a referenced descendant is missing."""
    def resolve(base, parts, links):
        for name in parts:
            if name == "..":
                require(stat.S_ISDIR(base.lstat().st_mode), f"{base}: ambiguous physical reference")
                base = base.parent
                continue
            entry = base / name
            try:
                info = entry.lstat()
            except FileNotFoundError:
                base = entry
                continue
            if stat.S_ISLNK(info.st_mode):
                require(entry not in links, f"{entry}: ambiguous physical reference")
                target = Path(os.readlink(entry))
                if target.is_absolute():
                    base = resolve(Path("/"), target.parts[1:], links | {entry})
                else:
                    base = resolve(base, target.parts, links | {entry})
                require(stamp(entry.lstat()) == stamp(info), f"{entry}: changed during resolution")
            else:
                base = entry
        return base

    require(path.is_absolute(), "expected an absolute reference")
    try:
        return resolve(Path("/"), path.parts[1:], set())
    except (NotADirectoryError, FileNotFoundError, RecursionError) as exc:
        raise ProtectionError(f"{path}: ambiguous physical reference") from exc


def pointer_path(body, name):
    parts = body.removesuffix("\n").split("\t")
    require(len(parts) == 2 and is_text(parts[0]) and is_text(parts[1])
            and Path(parts[1]).is_absolute(), f"{name}: invalid standing pointer")
    return Path(parts[1])


def protection_inputs(night, result_paths=()):
    """Read a fingerprint of current job/pointer inputs and collect their pins."""
    seen, pins = {}, {path: set() for path in result_paths}
    with ExitStack() as stack:
        try:
            root = stack.enter_context(directory(night))
        except FileNotFoundError:
            return seen, pins
        seen["."] = identity(os.fstat(root))
        for name in ("queue", "standing"):
            try:
                os.stat(name, dir_fd=root, follow_symlinks=False)
            except FileNotFoundError:
                continue
            with directory(name, parent=root) as subdir:
                seen[name] = identity(os.fstat(subdir))
                for filename in sorted(os.listdir(subdir)):
                    pointer = name == "standing" and filename.startswith("last-")
                    if not (pointer or filename.endswith(".job")):
                        continue
                    source = f"{name}/{filename}"
                    with regular(subdir, filename) as (stream, info):
                        body = stream.read()
                        seen[source] = (*stamp(info), hashlib.sha256(body).digest())
                    body = body.decode("utf-8")
                    require("\0" not in body, f"{source}: invalid protection text")
                    if pointer:
                        path = pointer_path(body, source)
                        require(os.path.isdir(path), f"{source}: missing standing target")
                        paths = (path,)
                    else:
                        paths = (path for line in body.splitlines() for path in reference_paths(line))
                        for result in result_paths:
                            if re.search(re.escape(str(result)) + r"""(?=$|[/\s"'=:,;()[\]{}<>|&])""", body):
                                pins[result].add(source)
                    for path in paths:
                        if not result_paths:
                            continue
                        physical = physical_path(path)
                        for result in result_paths:
                            if matches(result, path) or matches(result, physical):
                                pins[result].add(source)
    return seen, pins


def result_directories(parent, out, night, data):
    nights = {night, out / "night.noindex", *(Path(run["night"]) for run in data["runs"])}
    found = {}
    for name in sorted(os.listdir(parent)):
        if name == REGISTRY:
            continue
        info = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if stat.S_ISLNK(info.st_mode):
            found[name] = "symbolic link"
            continue
        if not stat.S_ISDIR(info.st_mode):
            continue
        path = out / name
        if any(matches(path, root) for root in nights):
            found[name] = "scheduler output"
        elif name in {rig + ".noindex" for rig in RIGS}:
            with directory(name, parent=parent) as rig:
                for leaf in sorted(os.listdir(rig)):
                    entry = os.stat(leaf, dir_fd=rig, follow_symlinks=False)
                    if stat.S_ISDIR(entry.st_mode):
                        found[f"{name}/{leaf}"] = "unregistered history"
                    elif stat.S_ISLNK(entry.st_mode):
                        found[f"{name}/{leaf}"] = "symbolic link"
        else:
            found[name] = "unregistered history"
    return found


def inventory_locked(out, night, parent, data):
    discovered = result_directories(parent, out, night, data)
    current = [run for run in data["runs"] if run["night"] == str(night)]
    paths = tuple(out / run["path"] for run in current)
    before, pins = protection_inputs(night, paths)
    valid, latest, bad_comparison = set(), {}, set()
    for run in current:
        path = run["path"]
        if discovered.get(path) != "unregistered history":
            continue
        try:
            with directory(path, parent=parent) as fd:
                if not same_directory(fd, run):
                    continue
                valid.add(path)
                if run["comparable"]:
                    if comparison_files(fd, run["kind"]) != run["comparison"]:
                        bad_comparison.add(path)
                    else:
                        latest[run["kind"]] = max(latest.get(run["kind"], 0), run["completion"])
        except (FileNotFoundError, NotADirectoryError):
            if path in valid:
                bad_comparison.add(path)
        except ProtectionError:
            if path in valid:
                bad_comparison.add(path)
            else:
                raise
    rows = []
    for run in data["runs"]:
        path, state = run["path"], run["state"]
        discovered.pop(path, None)
        reasons = []
        if run["night"] != str(night):
            reasons.append("different night root")
        else:
            if path not in valid:
                reasons.append("result directory missing or changed")
            reasons.extend(f"referenced by {source}" for source in sorted(pins[out / path]))
            if path in bad_comparison:
                reasons.append("comparison evidence missing, empty or changed")
            last = latest.get(run["kind"], 0)
            if run["comparable"] and last == run["completion"]:
                reasons.append("latest usable comparison")
            elif not last or not run["completion"] or last <= run["completion"]:
                reasons.append("no later usable comparison")
        hold = {"RUNNING": "run has not finished", "PENDING_REVIEW": "pending review",
                "KEEP": "permanent keep"}.get(state)
        if hold:
            reasons.append(hold)
        candidate = not reasons
        if candidate:
            reasons.append("reviewed and superseded")
        rows.append(row(data, run, reasons, candidate))
    rows.extend(row(data, {"path": path}, (reason,)) for path, reason in discovered.items())
    after, checked_pins = protection_inputs(night, paths)
    require(before == after and pins == checked_pins, "protection inputs changed during inventory")
    return sorted(rows, key=lambda item: item["path"])


def inventory(out, night):
    with locked(out, night) as args:
        return inventory_locked(*args)


@contextmanager
def eligible(out, night, run_id, revision):
    with locked(out, night) as (out, night, parent, data):
        require(is_number(revision) and revision == data["revision"], "stale registry revision")
        run = find_run(data, night, run_id)
        for item in inventory_locked(out, night, parent, data):
            if item["id"] == run_id:
                require(item["candidate"], "result is protected: " + ", ".join(item["reasons"]))
                with directory(run["path"], parent=parent) as fd:
                    require(same_directory(fd, run), "result directory identity changed")
                    yield item
                return
        raise ProtectionError("result missing from inventory")


def publish(out, night, name, date, path):
    require(isinstance(name, str) and SAFE_NAME.fullmatch(name), "invalid standing job name")
    require(is_text(date), "invalid standing date")
    path = absolute(path)
    filename = f"last-{name}"
    content = f"{date}\t{path}\n"
    with locked(out, night, create=True) as (_, night, _, _):
        with directory(path), directory(night / "standing") as standing:
            try:
                with regular(standing, filename):
                    pass
            except FileNotFoundError:
                pass
            write_atomic(standing, filename, content.encode())
    return content.rstrip("\n")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest="action", required=True)
    for action in ("begin", "finish", "inventory", "review", "keep", "publish"):
        command = commands.add_parser(action)
        command.add_argument("--out-root", required=True)
        command.add_argument("--night-root", required=True)
        if action in {"begin", "publish"}:
            command.add_argument("--path", required=True)
        if action in {"finish", "review", "keep"}:
            command.add_argument("--id", required=True)
        if action in {"review", "keep"}:
            command.add_argument("--revision", type=int, required=True)
        if action == "begin":
            command.add_argument("--kind", required=True)
        if action == "finish":
            command.add_argument("--exit", type=int, required=True)
            command.add_argument("--comparable", choices=("0", "1"), required=True)
        if action == "review":
            command.add_argument("--conclusion", required=True)
            command.add_argument("--block", required=True)
        if action == "publish":
            command.add_argument("--name", required=True)
            command.add_argument("--date", required=True)
    args = cli.parse_args()
    roots = args.out_root, args.night_root
    try:
        if args.action == "begin":
            result = begin(*roots, args.path, args.kind)
        elif args.action == "finish":
            result = finish(*roots, args.id, args.exit, args.comparable == "1")
        elif args.action == "inventory":
            result = inventory(*roots)
        elif args.action == "review":
            result = update_review(*roots, args.id, args.revision,
                                   {"conclusion": args.conclusion, "block": args.block})
        elif args.action == "keep":
            result = update_review(*roots, args.id, args.revision)
        else:
            result = publish(*roots, args.name, args.date, args.path)
    except (OSError, ValueError) as exc:
        print(f"night_protection: {exc}", file=sys.stderr)
        return 70
    print(result if isinstance(result, str) else json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())

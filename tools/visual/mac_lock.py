"""Guard one collector exec chain with the local macOS ownership record."""

from contextlib import contextmanager
import ctypes
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import uuid


PURPOSE = "SNAPSHOT-PERFORMANCE isolated Battery"
LOCK_ROOT = Path("/private/tmp") / f"moonport-mac-lock-{os.getuid()}"
OWNER = re.compile(r"run-[0-9a-f]{32}\Z")
PYTHON_NAME = re.compile(r"python(?:3(?:\.[0-9]+)?)?\Z", re.IGNORECASE)
CTL_KERN, KERN_PROCARGS2 = 1, 49


def require(condition, message):
    if not condition:
        raise ValueError(message)


def json_object(data):
    def unique(items):
        result = {}
        for key, value in items:
            require(key not in result, f"duplicate lock field {key}")
            result[key] = value
        return result

    return json.loads(data, object_pairs_hook=unique)


def process_arguments(pid):
    """Read the kernel's executable and argv without flattening arguments."""
    sysctl = ctypes.CDLL(None, use_errno=True).sysctl
    sysctl.argtypes = (ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p,
                       ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t)
    sysctl.restype = ctypes.c_int
    mib = (ctypes.c_int * 3)(CTL_KERN, KERN_PROCARGS2, pid)
    size = ctypes.c_size_t()
    if sysctl(mib, len(mib), None, ctypes.byref(size), None, 0) != 0:
        raise OSError(ctypes.get_errno(), f"cannot size argv for lock process {pid}")
    header = ctypes.sizeof(ctypes.c_int)
    require(size.value > header, f"missing argv for lock process {pid}")
    buffer = ctypes.create_string_buffer(size.value)
    if sysctl(mib, len(mib), buffer, ctypes.byref(size), None, 0) != 0:
        raise OSError(ctypes.get_errno(), f"cannot read argv for lock process {pid}")
    argc = ctypes.c_int.from_buffer_copy(buffer).value
    image, separator, following = buffer.raw[header:size.value].partition(b"\0")
    require(argc > 0 and image and separator, f"invalid argv for lock process {pid}")
    arguments = following.lstrip(b"\0").split(b"\0", argc)
    require(len(arguments) == argc + 1, f"truncated argv for lock process {pid}")
    return {"executable": os.fsdecode(image), "argv": [os.fsdecode(value) for value in arguments[:argc]]}


def process(pid, *, arguments=False):
    def field(name):
        result = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", name + "="],
                                env={"LC_ALL": "C"}, capture_output=True, text=True, timeout=5)
        require(result.returncode == 0 and result.stdout.strip(), f"unverifiable lock process {pid} {name}")
        return result.stdout.strip()

    start = " ".join(field("lstart").split())
    uid, parent = int(field("uid")), int(field("ppid"))
    command = field("command")
    invocation = process_arguments(pid) if arguments else {}
    require(start == " ".join(field("lstart").split()), f"lock process identity changed {pid}")
    return {"pid": pid, "uid": uid, "parent": parent, "start": start, "command": command, **invocation}


def external_invocation(holder, purpose):
    executable = Path(holder["executable"])
    argv = holder["argv"]
    return (executable.is_absolute() and PYTHON_NAME.fullmatch(executable.name) and len(argv) >= 8
            and PYTHON_NAME.fullmatch(Path(argv[0]).name) and argv[1] == "-IB"
            and Path(argv[2]).is_absolute() and Path(argv[2]).name == "mac_lock.py"
            and argv[3:7] == ["run", "--purpose", purpose, "--"] and bool(argv[7]))


@contextmanager
def guarded_directory(root, create=False):
    require(root.resolve() == root, "noncanonical lock directory")
    if create:
        try:
            root.mkdir(mode=0o700)
        except FileExistsError:
            pass
    directory = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        folder = os.fstat(directory)
        require(folder.st_uid == os.getuid() and stat.S_IMODE(folder.st_mode) == 0o700, "unsafe lock directory")
        flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK | (os.O_CREAT if create else 0)
        guard = os.open("guard", flags, 0o600, dir_fd=directory)
        try:
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
            named = os.stat("guard", dir_fd=directory, follow_symlinks=False)
            held = os.fstat(guard)
            require(stat.S_ISREG(held.st_mode) and held.st_uid == os.getuid() and held.st_nlink == 1
                    and os.path.samestat(held, named) and os.path.samestat(folder, root.lstat()),
                    "unsafe or replaced lock guard")
            yield directory
        finally:
            os.close(guard)
    finally:
        os.close(directory)


def read_record(directory):
    try:
        fd = os.open("lock.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
                and info.st_size > 0, "unsafe lock record")
        raw = stream.read()
        require(len(raw) == info.st_size and os.path.samestat(info, os.stat(
            "lock.json", dir_fd=directory, follow_symlinks=False)), "lock record changed")
    record = json_object(raw)
    require(type(record) is dict and record.keys() == {"owner", "pid", "purpose", "start", "since"}
            and type(record["pid"]) is int and record["pid"] > 1
            and all(type(record[key]) is str and record[key] for key in ("owner", "purpose", "start", "since"))
            and OWNER.fullmatch(record["owner"]) is not None, "unverifiable lock record")
    return record


def verify_outer(root, owner, descendant, *, expected=None, observe=process):
    with guarded_directory(root) as directory:
        record = read_record(directory)
        require(record and owner == record["owner"] and record["purpose"] == PURPOSE, "wrong external lock record")
        holder = observe(record["pid"], arguments=True)
        require(holder["pid"] == record["pid"] and holder["uid"] == os.getuid()
                and holder["start"] == record["start"]
                and external_invocation(holder, record["purpose"]),
                "unverified external lock holder command or identity")
        pid, seen = descendant, set()
        while pid != holder["pid"]:
            require(pid > 1 and pid not in seen, "external lock holder is not a live ancestor")
            seen.add(pid)
            row = observe(pid)
            require(row["pid"] == pid and row["uid"] == os.getuid(), "external lock ancestry uid differs")
            pid = row["parent"]
        require(bool(seen) and observe(pid, arguments=True) == holder and read_record(directory) == record,
                "external lock facts changed during inspection")
        facts = {"record": record, "holder": holder}
        require(expected is None or expected == facts, "external lock differs from frozen ownership")
        return facts


def replace_record(directory, record):
    name = record["owner"] + ".json"
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(record, handle, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(name, "lock.json", src_dir_fd=directory, dst_dir_fd=directory)
        os.fsync(directory)
    finally:
        try:
            os.unlink(name, dir_fd=directory)
        except FileNotFoundError:
            pass


@contextmanager
def standalone(root, purpose, *, observe=process, probe=os.kill):
    with guarded_directory(root, create=True) as directory:
        previous = read_record(directory)
        if previous is not None:
            try:
                probe(previous["pid"], 0)
            except ProcessLookupError:
                pass
            else:
                current = observe(previous["pid"])
                require(current["start"] != previous["start"], "macOS ownership is busy")
        record = {"owner": "run-" + uuid.uuid4().hex, "purpose": purpose, "pid": os.getpid(),
                  "start": observe(os.getpid())["start"], "since": datetime.now(timezone.utc).isoformat()}
        replace_record(directory, record)
        require(read_record(directory) == record, "lock acquisition differs at readback")
    try:
        yield record["owner"]
    finally:
        with guarded_directory(root) as directory:
            require(read_record(directory) == record, "refusing to release a changed lock")
            os.unlink("lock.json", dir_fd=directory)
            os.fsync(directory)


def run_child(argv, owner):
    signals = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)
    child = None
    stopped = None

    def forward(signum, _frame):
        nonlocal stopped
        if stopped is None:
            stopped = signum
        if child is not None and child.returncode is None:
            child.send_signal(signum)

    for signum in signals:
        signal.signal(signum, forward)
    if stopped is not None:
        return -stopped
    child = subprocess.Popen(argv, env=dict(os.environ, MAC_LOCK_OWNER=owner))
    if stopped is not None:
        child.send_signal(stopped)
    code = child.wait()
    return -stopped if stopped is not None and code == 0 else code


def main(args):
    require(len(args) >= 5 and args[:2] == ["run", "--purpose"] and args[2] and args[3] == "--",
            "expected run --purpose PURPOSE -- COMMAND...")
    require(not {"MAC_LOCK_DIR", "MAC_LOCK_OWNER"}.intersection(os.environ), "inherited lock override or owner")
    outer = Path(__file__).with_name("outer-lock.json")
    pin = None
    if args[-3] == "_collect":
        request = Path(args[-2]).read_bytes()
        require(hashlib.sha256(request).hexdigest() == args[-1], "changed collector request at lock acquisition")
        pin = json_object(request)["config"]["pins"].get(str(outer))
    require(os.path.lexists(outer) == (pin is not None), "missing or unpinned external lock input")
    if pin is not None:
        require(args[2] == PURPOSE and outer.resolve(strict=True) == outer, "invalid external lock input")
        with outer.open("rb") as handle:
            info = os.fstat(handle.fileno())
            data = handle.read()
            require((info.st_dev, info.st_ino, info.st_size, hashlib.sha256(data).hexdigest())
                    == (pin["device"], pin["inode"], pin["length"], pin["sha256"]), "external lock input changed")
        pinned = json_object(data)
        owner = pinned["record"]["owner"]
        verify_outer(LOCK_ROOT, owner, os.getpid(), expected=pinned)
        return run_child(args[4:], owner)
    with standalone(LOCK_ROOT, args[2]) as owner:
        return run_child(args[4:], owner)


if __name__ == "__main__":
    try:
        result = main(sys.argv[1:])
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"macOS ownership failed: {error}", file=sys.stderr)
        sys.exit(70)
    if result < 0:
        try:
            signal.signal(-result, signal.SIG_DFL)
        except (OSError, ValueError):
            pass
        os.kill(os.getpid(), -result)
    sys.exit(result)

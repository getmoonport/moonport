"""Measure a single foreground subprocess tree on macOS."""

import ctypes
from contextlib import contextmanager
import errno
import json
import os
import resource
import signal
import statistics
import subprocess
import threading
import time


_SAMPLE_INTERVAL = 0.1
_MEMORY_BUDGET = 1_500_000_000
_PERSISTENT_FAILURES = 3
_RUSAGE_INFO_V0 = 0


class _RusageInfoV0(ctypes.Structure):
    _fields_ = [
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
    ]


class SwapUsage(ctypes.Structure):
    _fields_ = [("total",ctypes.c_uint64),("available",ctypes.c_uint64),("used",ctypes.c_uint64),
                ("pagesize",ctypes.c_uint32),("encrypted",ctypes.c_uint32)]

sysctl = ctypes.CDLL("/usr/lib/libSystem.B.dylib",use_errno=True).sysctlbyname
sysctl.argtypes = (ctypes.c_char_p,ctypes.c_void_p,ctypes.POINTER(ctypes.c_size_t),ctypes.c_void_p,ctypes.c_size_t)
sysctl.restype = ctypes.c_int
def get_kernel(name,value):
    n=ctypes.c_size_t(ctypes.sizeof(value))
    if sysctl(name,ctypes.byref(value),ctypes.byref(n),None,0) != 0 or n.value != ctypes.sizeof(value):
        raise OSError(ctypes.get_errno(),name)
    return value
def system_memory():
    used=get_kernel(b"vm.swapusage",SwapUsage()).used
    level=get_kernel(b"kern.memorystatus_vm_pressure_level",ctypes.c_int()).value
    return {"swap_used_bytes":used,"pressure":level}

class _Libproc:
    def __init__(self):
        lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        self._list = lib.proc_listchildpids
        self._list.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_int)
        self._list.restype = ctypes.c_int
        self._rusage = lib.proc_pid_rusage
        self._rusage.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_void_p)
        self._rusage.restype = ctypes.c_int

    def footprint(self, pid):
        return self.identity(pid)[1]

    def identity(self, pid):
        info = _RusageInfoV0()
        if self._rusage(pid, _RUSAGE_INFO_V0, ctypes.byref(info)) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))
        return info.ri_proc_start_abstime, info.ri_phys_footprint

    def _children(self, pid):
        capacity = 32
        while True:
            pids = (ctypes.c_int * capacity)()
            ctypes.set_errno(0)
            count = self._list(pid, pids, ctypes.sizeof(pids))
            error = ctypes.get_errno()
            if count < 0 or (count == 0 and error):
                raise OSError(error, os.strerror(error))
            if count < capacity:
                return pids[:count]
            capacity *= 2

    def sample(self, launcher, child):
        by_pid = {launcher: self.footprint(launcher)}
        pending = [child]
        while pending:
            pid = pending.pop()
            if pid in by_pid:
                continue
            try:
                by_pid[pid] = self.footprint(pid)
                pending.extend(self._children(pid))
            except OSError as exc:
                if exc.errno != errno.ESRCH:
                    raise
        return by_pid

    def tree(self, launcher):
        pending, found = [launcher], {}
        while pending:
            pid = pending.pop()
            if pid in found:
                continue
            try:
                found[pid] = self.identity(pid)
                pending.extend(self._children(pid))
            except OSError as exc:
                if pid == launcher or exc.errno != errno.ESRCH:
                    raise
        return found


def _cpu_seconds():
    own = resource.getrusage(resource.RUSAGE_SELF)
    children = resource.getrusage(resource.RUSAGE_CHILDREN)
    return own.ru_utime + own.ru_stime + children.ru_utime + children.ru_stime


def run_metered(cmd, *, log_path, **kwargs):
    """Run cmd with subprocess.run arguments and write an exclusive JSON log."""
    input_data = kwargs.pop("input", None)
    capture_output = kwargs.pop("capture_output", False)
    timeout = kwargs.pop("timeout", None)
    check = kwargs.pop("check", False)
    if input_data is not None:
        if kwargs.get("stdin") is not None:
            raise ValueError("stdin and input arguments may not both be used")
        kwargs["stdin"] = subprocess.PIPE
    if capture_output:
        if kwargs.get("stdout") is not None or kwargs.get("stderr") is not None:
            raise ValueError("stdout and stderr arguments may not be used with capture_output")
        kwargs["stdout"] = kwargs["stderr"] = subprocess.PIPE

    libproc = _Libproc()
    launcher = os.getpid()
    probe_us = []
    for _ in range(21):
        probe_start = time.perf_counter_ns()
        libproc.footprint(launcher)
        probe_us.append((time.perf_counter_ns() - probe_start) / 1_000)

    samples = []
    max_bytes = 0
    failures = 0
    stop_reason = None
    with open(log_path, "x", encoding="utf-8") as log:
        cpu_start = _cpu_seconds()
        start = time.monotonic()
        try:
            with subprocess.Popen(cmd, **kwargs) as process:
                deadline = None if timeout is None else time.monotonic() + timeout
                try:
                    while True:
                        sampled_at = time.monotonic()
                        reason = None
                        try:
                            by_pid = libproc.sample(launcher, process.pid)
                            system = system_memory()
                        except OSError:
                            failures += 1
                            if failures >= _PERSISTENT_FAILURES:
                                reason = "measurement_failed"
                        else:
                            failures = 0
                            total_bytes = sum(by_pid.values())
                            samples.append({
                                "elapsed_s": sampled_at - start,
                                "total_bytes": total_bytes,
                                "by_pid": by_pid, **system,
                            })
                            max_bytes = max(max_bytes, total_bytes)
                            if total_bytes > _MEMORY_BUDGET:
                                reason = "memory_budget"
                        if reason and stop_reason is None:
                            stop_reason = reason
                            # The same thread waits and signals this owned child.
                            process.terminate()

                        wake_at = sampled_at + _SAMPLE_INTERVAL
                        if deadline is not None:
                            wake_at = min(wake_at, deadline)
                        wait_seconds = max(0, wake_at - time.monotonic())
                        try:
                            stdout, stderr = process.communicate(input_data, timeout=wait_seconds)
                            break
                        except subprocess.TimeoutExpired as exc:
                            if deadline is not None and time.monotonic() >= deadline:
                                raise subprocess.TimeoutExpired(
                                    process.args, timeout, output=exc.output, stderr=exc.stderr
                                ) from None
                            # communicate retains partial output and sends input only once.
                            input_data = None
                except BaseException:
                    process.kill()
                    raise
                returncode = process.returncode
        finally:
            wall_s = time.monotonic() - start
            json.dump({
                "samples": samples, "launcher": launcher, "controller": process.pid if samples else None,
                "max_bytes": max_bytes,
                "sample_count": len(samples),
                "cpu_s": _cpu_seconds() - cpu_start,
                "wall_s": wall_s,
                "probe_median_us": statistics.median(probe_us),
                "probe_max_us": max(probe_us),
                "stop_reason": stop_reason,
            }, log, separators=(",", ":"))
            log.write("\n")

    if stop_reason is not None or not samples:
        raise Stopped(stop_reason or "missing footprint coverage")
    if check and returncode:
        raise subprocess.CalledProcessError(returncode, process.args, stdout, stderr)
    return subprocess.CompletedProcess(process.args, returncode, stdout, stderr)


class Stopped(RuntimeError):
    pass


class Meter:
    """Account for the supervisor and its descendants from one job clock at a time."""

    def __init__(self, *, inspect=None, clock=time.monotonic, interrupt=None):
        self.inspect = _Libproc() if inspect is None else inspect
        self.clock = clock
        self.interrupt = interrupt
        self.launcher = os.getpid()
        self.current = None
        self.first_failure = None
        self.owned = {}
        self.mutex = threading.RLock()
        self.shutdown = threading.Event()

    def __enter__(self):
        self.thread = threading.Thread(target=self.monitor, name="snapshot-footprint", daemon=True)
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.shutdown.set()
        self.thread.join()

    def monitor(self):
        while not self.shutdown.wait(_SAMPLE_INTERVAL):
            stop = False
            with self.mutex:
                if self.current is not None and self.first_failure is None:
                    self.sample()
                    if self.clock() >= self.current["deadline"]:
                        self.fail(f"{self.current['name']} exceeded its deadline")
                    stop = self.first_failure is not None
            if stop and self.interrupt is not None:
                self.interrupt()

    def fail(self, reason):
        if self.first_failure is None:
            self.first_failure = reason

    def sample(self):
        job, now = self.current, self.clock()
        try:
            identities = self.inspect.tree(self.launcher)
            if self.launcher not in identities:
                raise OSError("controller missing from footprint sample")
        except OSError as error:
            job["failures"] += 1
            job["sample_error"] = str(error)
            if job["failures"] >= _PERSISTENT_FAILURES:
                self.fail("three consecutive footprint samples failed: " + str(error))
        else:
            job["failures"] = 0
            for pid, (identity, _) in identities.items():
                if pid != self.launcher:
                    self.owned[pid] = identity
                    job["identities"][str(pid)] = identity
            by_pid = {pid: size for pid, (_, size) in identities.items()}
            total = sum(by_pid.values())
            job["samples"].append({"elapsed_s": now - job["start"], "total_bytes": total, "by_pid": by_pid})
            job["max_bytes"] = max(job["max_bytes"], total)
            if total > _MEMORY_BUDGET:
                self.fail(f"footprint {total} exceeds {_MEMORY_BUDGET} bytes")

    def checkpoint(self):
        with self.mutex:
            if self.current is not None and self.clock() >= self.current["deadline"]:
                self.fail(f"{self.current['name']} exceeded its deadline")
            if self.first_failure is not None:
                raise Stopped(self.first_failure)

    @contextmanager
    def job(self, name, log_path, timeout, *, commit=None):
        with self.mutex:
            self.checkpoint()
            if self.current is not None:
                raise Stopped("overlapping footprint jobs")
            now = self.clock()
            job = {"name": name, "start": now, "deadline": now + timeout, "max_bytes": 0,
                   "samples": [], "failures": 0, "identities": {}, "sample_error": None}
            self.current = job
            self.sample()
        failure = None
        try:
            self.checkpoint()
            yield job
        except BaseException as error:
            failure = str(error) or type(error).__name__
            raise
        finally:
            with self.mutex:
                try:
                    self.checkpoint()
                except Stopped:
                    pass
                self.sample()
                if not job["samples"]:
                    self.fail("missing operating footprint coverage")
                if commit is not None and job["failures"]:
                    self.fail("missing successful final publication footprint sample: " + job["sample_error"])
                evidence = {key: value for key, value in job.items() if key not in ("start", "deadline")}
                evidence.update(stop_reason=self.first_failure or failure, wall_s=self.clock() - now,
                                sample_count=len(job["samples"]))
                try:
                    with open(log_path, "x", encoding="utf-8") as log:
                        json.dump(evidence, log, separators=(",", ":"))
                        log.write("\n")
                    if failure is None:
                        self.checkpoint()
                        if commit is not None:
                            commit()
                finally:
                    self.current = None

    def surviving(self):
        with self.mutex:
            for pid, (identity, _) in self.inspect.tree(self.launcher).items():
                if pid != self.launcher:
                    self.owned[pid] = identity
            found = {}
            for pid, identity in self.owned.items():
                try:
                    current, _ = self.inspect.identity(pid)
                except ProcessLookupError:
                    continue
                if current == identity:
                    found[pid] = identity
            return found

    def teardown(self, reap, *, retained=()):
        """Stop only still-identical descendants, including nested process groups."""
        events = []
        def active():
            return {pid: identity for pid, identity in self.surviving().items() if pid not in retained}

        for signum, allowance in ((signal.SIGTERM, 5), (signal.SIGKILL, 5)):
            for pid, identity in active().items():
                try:
                    actual, _ = self.inspect.identity(pid)
                    if actual == identity:
                        os.kill(pid, signum)
                        events.append((pid, identity, int(signum)))
                except ProcessLookupError:
                    pass
            until = self.clock() + allowance
            reap()
            while active() and self.clock() < until:
                time.sleep(0.02)
                reap()
        return {"signals": events, "survivors": active()}

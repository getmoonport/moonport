"""Stage the public snapshot artifacts from verified serial range receipts."""

from collections import Counter
from decimal import Decimal
import os
from pathlib import Path
import signal
import struct
import zlib


WIDTH = 1640
ROW_HEIGHT = 402
TOP = 50
BOTTOM = 20
STRIP_ROWS = 16


def copy_original(B, path, pin, target):
    data, actual = B.file_fact(path, relative=path.parents[len(Path(pin["path"]).parts) - 1])
    B.need(actual == pin, "snapshot original changed before copy: " + str(path))
    B.write(target, data)
    copied = B.digest_fact(target)
    B.need(B.digest_fact(path) == dict(pin, path=str(path)) and
           all(copied[key] == pin[key] for key in ("sha256", "length")), "snapshot copy differs: " + str(target))
    return copied


def comparator_intervals(B, data, entries):
    intervals, starts, exits = {}, {}, {}
    for line in B.lines(data):
        row = B.parse((line + "\n").encode())
        key, data = row["occurrence"], row["data"]
        if row["kind"] == "comparison-interval":
            B.fields(data, "pid startNS endNS")
            B.need(key not in intervals and 0 < data["startNS"] <= data["endNS"], "invalid comparison timing")
            intervals[key] = data
        elif row["kind"] in ("spawn", "exit") and data.get("role") == "comparator":
            found = starts if row["kind"] == "spawn" else exits
            B.need(key not in found, "duplicate comparison process")
            if row["kind"] == "exit":
                B.need(data["status"] == B.status(0), "failed sealed comparator")
            found[key] = data["pid"]
    B.need(set(intervals) == set(starts) == set(exits) == {entry["occurrence"] for entry in entries}
           and all(starts[key] == exits[key] == row["pid"] for key, row in intervals.items()),
           "missing comparison timing or lifecycle")
    return sum(row["endNS"] - row["startNS"] for row in intervals.values())


class Results:
    def __init__(self, E, out, names, patterns, matches, reference_inventory):
        self.E, self.B = E, E.B
        self.out, self.stage = out, out / ".publish"
        self.names, self.patterns, self.matches = names, patterns, matches
        self.references = {Path(name).stem for name in reference_inventory
                           if Path(name).parent == Path("Tests/Snapshots") and name.endswith(".png")}
        self.refs = Path.cwd() / "Tests/Snapshots"
        self.staged = {}
        self.out_pin = self.B.directory_fact(out, private=True)
        self.B.private_dir(self.stage)
        self.stage_pin = self.B.directory_fact(self.stage, private=True)
        for directory in ("current", "diff"):
            self.B.private_dir(self.stage / directory)

    def write(self, name, data):
        path = self.stage / name
        self.B.write(path, data)
        self.staged[name] = self.B.digest_fact(path, empty=True)

    def collect(self, groups, check):
        B = self.B
        rows, execution, masks, occurrences = {}, [], set(), set()
        render, compare = Decimal(0), 0
        with (self.stage / "swift-test.log").open("xb") as log:
            for entries, closure in groups:
                check()
                group = Path(closure["report"]["path"]).parent.parent
                seal = B.parse(B.read(closure["seal"]["path"]))
                sealed = {pin["path"]: pin for pin in seal["files"]}

                def sealed_data(path, empty=False):
                    data, pin = B.file_fact(path, empty=empty)
                    B.need(sealed[str(path)] == pin, "unsealed or changed snapshot evidence " + str(path))
                    return data

                journal = group / "observation/journal.jsonl"
                compare += comparator_intervals(B, sealed_data(journal), entries)
                for entry in entries:
                    state, occurrence = entry["state"], entry["occurrence"]
                    B.need(state in self.names and state not in rows and occurrence not in occurrences,
                           "unexpected or duplicate acknowledged state " + state)
                    occurrences.add(occurrence)
                    execution.append(state)
                    root, output = group / "root", Path(entry["output"])
                    originals = {pin["role"]: {key: value for key, value in pin.items() if key != "role"}
                                 for pin in entry["originals"]}
                    B.need(len(originals) == len(entry["originals"]), "duplicate snapshot original role")
                    row, verdict = B.result_row(sealed_data(output / "results.tsv"), state, state in self.references)
                    B.need(entry["reference"] == B.comparison_reference(row, verdict), "changed native verdict")
                    roles = {"png", "rendered.tsv", "timing.txt", "results.tsv", "compare.log"}
                    if verdict == "CHANGED":
                        roles.add("mask")
                        masks.add(state)
                    B.need(set(originals) == roles and set(os.listdir(output / "diff")) ==
                           ({state + ".png"} if verdict == "CHANGED" else set()), "wrong original or mask set")
                    for role, name in (("png", f"current/{state}.png"), ("mask", f"diff/{state}.png")):
                        if role in originals:
                            path = output / name
                            pin = originals[role]
                            B.need(path == root / pin["path"] and sealed[str(path)] == dict(pin, path=str(path)),
                                   "wrong sealed snapshot original")
                            self.staged[name] = copy_original(B, path, pin, self.stage / name)
                    render += Decimal(sealed_data(output / "timing.txt").decode().split(": ", 1)[1].strip())
                    rows[state] = (row, verdict)
                log.write(sealed_data(group / "root/swift-test.log"))
            log.flush()
            os.fsync(log.fileno())
        self.staged["swift-test.log"] = B.digest_fact(self.stage / "swift-test.log")
        B.need(set(rows) == set(self.names) and len(rows) == len(self.names), "incomplete acknowledged snapshot set")
        self.current, self.masks = set(self.names), masks
        ordered = [rows[name] for name in self.names]
        for name in sorted(self.references - rows.keys(), key=str.encode):
            if self.matches(name):
                row = f"{name}\tn/a\t0\t-\t-\t-\t0 px\tORPHAN-REF\t-\n".encode()
                ordered.append((row, "ORPHAN-REF"))
                rows[name] = ordered[-1]
        orphans = [line.split("\t", 1)[0] for line in B.lines(B.read(self.refs / "manifest.txt")) if not line.startswith("#")]
        self.orphans = [name for name in orphans if name not in rows and self.matches(name)]
        self.counts = Counter(verdict for _, verdict in ordered)
        header = ("\t".join(B.COLUMNS) + "\n").encode()
        footer = "".join(f"# only: {p}\n" for p in self.patterns)
        footer += f"# complete {len(self.names)} states" + (" (filtered)" if self.patterns else "") + "\n"
        self.write("rendered.tsv", "".join(f"{name}\tok\n" for name in self.names).encode() + footer.encode())
        self.write("results.tsv", header + b"".join(row for row, _ in ordered) + footer.encode())
        self.write("timing.txt", f"render_seconds: {render}\ncompare_seconds: {Decimal(compare) / 1000000000}\n".encode())
        self.write("manifest-orphans.txt", "".join(name + "\n" for name in self.orphans).encode())
        self.differences = [row for row, verdict in ordered if verdict != "same"]
        if self.differences:
            self.write("sheet-results.tsv", header + b"".join(self.differences))
        return execution

    def verify(self, check):
        B = self.B
        B.need(B.directory_fact(self.out, private=True) == self.out_pin
               and B.directory_fact(self.stage, private=True) == self.stage_pin, "changed snapshot staging directory")
        allowed = {Path(name).parts[0] for name in self.staged} | {"current", "diff"}
        B.need(set(os.listdir(self.stage)) == allowed and
               set(os.listdir(self.stage / "current")) == {s + ".png" for s in self.current} and
               set(os.listdir(self.stage / "diff")) == {s + ".png" for s in self.masks},
               "wrong staged snapshot membership")
        for name, pin in self.staged.items():
            check()
            path = self.stage / name
            B.need(B.digest_fact(path, empty=True) == pin, "changed staged snapshot file " + name)
            with path.open("rb") as handle:
                os.fsync(handle.fileno())
        for path in (self.stage / "current", self.stage / "diff", self.stage):
            with B.directory(path) as fd:
                os.fsync(fd)

    def publish(self, coordinator, check, metered):
        B = self.B
        publish = {Path(name).parts[0] for name in self.staged} | {"current", "diff"}
        parent = None
        pending = self.out / ".verified-results.tsv"

        def binding(fd):
            info = os.stat(pending.name, dir_fd=fd, follow_symlinks=False)
            return info.st_dev, info.st_ino, info.st_size, info.st_mode, info.st_mtime_ns, info.st_ctime_ns

        def commit():
            blocked = set(B.PROTECTED_SIGNALS)
            previous = signal.pthread_sigmask(signal.SIG_BLOCK, blocked)
            try:
                check()
                B.validate_fd(parent, self.out, True)
                B.need(binding(parent) == pending_stat,
                       "staged snapshot results changed at publication boundary")
                B.need(not signal.sigpending().intersection(blocked), "cancelled before snapshot publication")
                coordinator.exclusive_rename(parent, pending.name, "results.tsv")
            finally:
                with B.owned_transition():
                    signal.pthread_sigmask(signal.SIG_SETMASK, previous)

        try:
            with metered(commit), B.directory(self.out) as opened:
                B.need(B.directory_fact(self.out, private=True) == self.out_pin
                       and B.directory_fact(self.stage, private=True) == self.stage_pin
                       and not set(os.listdir(opened)).intersection(publish), "occupied snapshot publication path")
                for name in sorted(publish - {"results.tsv"}):
                    check()
                    coordinator.exclusive_rename(opened, ".publish/" + name, name)
                coordinator.exclusive_rename(opened, ".publish/results.tsv", pending.name)
                os.rmdir(".publish", dir_fd=opened)
                os.fsync(opened)
                pending_stat = binding(opened)
                B.need(B.digest_fact(pending) == dict(self.staged["results.tsv"], path=str(pending)),
                       "staged snapshot results changed immediately before publication")
                B.need(binding(opened) == pending_stat, "staged snapshot results changed during final digest")
                parent = os.dup(opened)
        finally:
            if parent is not None:
                os.close(parent)

    def summary(self):
        for state in self.orphans:
            print(f"MANIFEST-ORPHAN: {state} (in Tests/Snapshots/manifest.txt, not rendered by the suite)")
        scope = ""
        if self.patterns:
            words = " ".join(self.patterns)
            print(f"FILTERED RUN: only states matching {words}; references outside the filter were not checked. Not a full baseline check.")
            scope = f" FILTERED only='{words}'"
        if self.differences:
            print(f"contact sheet: {self.out / 'contact-sheet.png'}")
        counts = self.counts
        print(f"SNAPSHOTS:{scope} same={counts['same']} changed={counts['CHANGED']} size={counts['SIZE-CHANGED']}"
              f" noref={counts['NO-REF']} orphan={counts['ORPHAN-REF']} morphan={len(self.orphans)} run={self.out}")
        return 2 if self.differences or self.orphans else 0


def strip_height(start, count, rows):
    return count * ROW_HEIGHT + (TOP if start == 0 else 0) + (BOTTOM if start + count == rows else 0)


def chunk(output, kind, data):
    output.write(struct.pack(">I", len(data)))
    output.write(kind)
    output.write(data)
    output.write(struct.pack(">I", zlib.crc32(data, zlib.crc32(kind))))


def stream_sheet(B, target, rows, producer, job, check):
    B.need(rows > 0, "empty contact sheet")
    height = TOP + ROW_HEIGHT * rows + BOTTOM
    scanline = WIDTH * 4
    produced = 0
    with target.open("xb") as output:
        output.write(b"\x89PNG\r\n\x1a\n")
        chunk(output, b"IHDR", struct.pack(">IIBBBBB", WIDTH, height, 8, 6, 0, 0, 0))
        chunk(output, b"sRGB", b"\x00")
        stream = zlib.compressobj()
        for start in range(0, rows, STRIP_ROWS):
            count = min(STRIP_ROWS, rows - start)
            expected = strip_height(start, count, rows)
            with job(start), producer(start, count) as strip:
                for _ in range(expected):
                    check()
                    data = strip.read(scanline)
                    B.need(len(data) == scanline, "short contact sheet strip")
                    compressed = stream.compress(b"\x00" + data)
                    if compressed:
                        chunk(output, b"IDAT", compressed)
                B.need(not strip.read(1), "oversized contact sheet strip")
                produced += expected
        with job(rows):
            B.need(produced == height, "contact sheet scanline count differs")
            chunk(output, b"IDAT", stream.flush())
            chunk(output, b"IEND", b"")
            output.flush()
            os.fsync(output.fileno())
            return B.digest_fact(target)

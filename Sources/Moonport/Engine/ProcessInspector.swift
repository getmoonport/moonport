// Engine/ProcessInspector.swift
// On-demand process detail and identity checks. The legacy signal helper is separate from SoC actions.
import Foundation
import Darwin

struct ProcDetail: Equatable, Sendable {
    var path: String?      // full executable path, nil if unavailable
    var owner: String?     // user name of the process owner (numeric uid when no passwd entry), nil if unavailable
}

struct SocProcessGeneration: Equatable, Sendable {
    let id: SocProcessID
    let realUID: uid_t
    let effectiveUID: uid_t
    let isSystem: Bool
}

enum SocProcessLookup: Equatable, Sendable {
    case absent
    case known(SocProcessGeneration)
    case indeterminate(Int32?)
}

enum SocAction: Equatable, Sendable { case quit, force }

struct SocActionCapabilities: Equatable, Sendable {
    var canQuit = false
    var canForce = false

    func allows(_ action: SocAction) -> Bool {
        action == .quit ? canQuit : canForce
    }
}

enum SocActionPolicy {
    struct Caller: Sendable {
        let pid: Int32
        let realUID: uid_t
        let effectiveUID: uid_t
    }

    static func evaluate(sample: SocProcessID?, current: SocProcessGeneration?, caller: Caller,
                         capabilities: SocActionCapabilities) -> SocActionCapabilities {
        ownsInstance(sample: sample, current: current, caller: caller) ? capabilities : SocActionCapabilities()
    }

    static func ownsInstance(sample: SocProcessID?, current: SocProcessGeneration?, caller: Caller) -> Bool {
        guard let sample, let current, sample == current.id,
              sample.pid > 1, sample.pid != caller.pid,
              !current.isSystem, caller.realUID != 0, caller.realUID == caller.effectiveUID,
              current.realUID == caller.realUID, current.effectiveUID == caller.effectiveUID else {
            return false
        }
        return true
    }

    static func nativeInspection(sample: SocProcessID, current: SocProcessGeneration, caller: Caller, detail: ProcDetail,
                                 application: (any SocNativeApplicationHandle)?) -> SocProcessInspection {
        let target = detail.path != nil && ownsInstance(sample: sample, current: current, caller: caller)
            ? application.map(SocActionTarget.native) : nil
        let eligible = target != nil
        return SocProcessInspection(id: sample, detail: detail, verifiedPath: detail.path, generation: current,
                                    capabilities: .init(canQuit: eligible, canForce: eligible), target: target)
    }
}

enum SocActionOutcome: Equatable, Sendable {
    case cancelled, stale, sent, exited, stillPresent, refused, permissionDenied
    case unreadable(Int32?)
}

/// The native adapter retains the application object and its verified identity for dispatch.
protocol SocNativeApplicationHandle: Sendable {
    func matches(_ other: any SocNativeApplicationHandle) -> Bool
}

struct SocNativeLaunchIdentity: Equatable, Sendable {
    let executable: String
    let launchedAt: Date
    let bundle: URL
    let bundleIdentifier: String
    let signingIdentifier: String
    let codeHash: Data
}

enum SocActionTarget: Equatable, Sendable {
    case native(any SocNativeApplicationHandle)
    case fixture(UUID)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.native(a), .native(b)): return a.matches(b)
        case let (.fixture(a), .fixture(b)): return a == b
        default: return false
        }
    }
}

struct SocProcessInspection: Equatable, Sendable {
    let id: SocProcessID
    let detail: ProcDetail
    let verifiedPath: String?
    let generation: SocProcessGeneration
    let capabilities: SocActionCapabilities
    let target: SocActionTarget?

    var canQuit: Bool { capabilities.canQuit }
    var canForce: Bool { capabilities.canForce }
}

/// Cancellation and dispatch race only for this decision, after all inspection I/O.
final class SocActionDispatch: @unchecked Sendable {
    private enum State { case pending, cancelled, sending, sent, finished }
    private let lock = NSLock()
    private var state = State.pending

    /// True if the request has not entered the sender and can still be discarded.
    @discardableResult
    func cancel() -> Bool {
        lock.withLock {
            if state == .pending { state = .cancelled }
            return state == .cancelled
        }
    }

    var wasSent: Bool { lock.withLock { state == .sent } }
    var isCancelled: Bool { lock.withLock { state == .cancelled } }

    func commit(_ send: () -> SocActionOutcome) -> SocActionOutcome {
        let committed = lock.withLock {
            guard state == .pending else { return false }
            state = .sending
            return true
        }
        guard committed else { return .cancelled }
        // Enter synchronously, without holding the lock across a framework call.
        let outcome = send()
        lock.withLock { state = outcome == .sent ? .sent : .finished }
        return outcome
    }
}

/// A transport owns inspection, dispatch and verification. Native dispatch accepts only
/// native handles, which fixtures cannot acquire by sharing a PID with a real process.
struct SocActionTransport: Sendable {
    enum Mode: Equatable, Sendable { case native, fixture }

    let mode: Mode
    private let inspectOperation: @Sendable (SocProcessID) -> SocProcessInspection?
    private let send: @Sendable (SocAction, SocActionTarget) -> SocActionOutcome
    private let verify: @Sendable (Int32) -> SocProcessLookup

    init(mode: Mode, inspect: @escaping @Sendable (SocProcessID) -> SocProcessInspection?,
         send: @escaping @Sendable (SocAction, SocActionTarget) -> SocActionOutcome,
         verify: @escaping @Sendable (Int32) -> SocProcessLookup) {
        self.mode = mode
        self.inspectOperation = inspect
        self.send = send
        self.verify = verify
    }

    private func accepts(_ target: SocActionTarget) -> Bool {
        switch (mode, target) {
        case (.native, .native), (.fixture, .fixture): return true
        default: return false
        }
    }

    func inspect(_ id: SocProcessID) -> SocProcessInspection? {
        guard let evidence = inspectOperation(id), evidence.id == id,
              evidence.generation.id == id, evidence.target.map(accepts) ?? true else { return nil }
        return evidence
    }

    func request(_ action: SocAction, original: SocProcessInspection, confirmed: Bool = false,
                 dispatch: SocActionDispatch = SocActionDispatch()) async -> SocActionOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard action != .force || confirmed else { return .cancelled }
        guard let target = original.target, accepts(target), original.verifiedPath != nil,
              original.capabilities.allows(action) else { return .permissionDenied }
        return await withTaskCancellationHandler {
            let outcome = await Task.detached {
                revalidateAndSend(action, original: original, target: target, dispatch: dispatch)
            }.value
            return dispatch.isCancelled ? .cancelled : outcome
        } onCancel: {
            dispatch.cancel()
        }
    }

    private func revalidateAndSend(_ action: SocAction, original: SocProcessInspection,
                                   target: SocActionTarget, dispatch: SocActionDispatch) -> SocActionOutcome {
        guard !dispatch.isCancelled else { return .cancelled }
        guard let current = inspect(original.id), current.generation == original.generation,
              original.verifiedPath == current.verifiedPath else { return .stale }
        guard let currentTarget = current.target else { return .permissionDenied }
        guard currentTarget == target else { return .stale }
        guard current.capabilities.allows(action) else { return .permissionDenied }
        return dispatch.commit { send(action, target) }
    }

    func verifyExit(of id: SocProcessID) -> SocActionOutcome {
        switch verify(id.pid) {
        case .absent: return .exited
        case .known(let generation) where generation.id.pid == id.pid:
            return generation.id == id ? .stillPresent : .exited
        case .known: return .unreadable(nil)
        case .indeterminate(let reason): return .unreadable(reason)
        }
    }
}

enum ProcessInspector {

    // `PROC_PIDPATHINFO_MAXSIZE` (4*MAXPATHLEN) isn't importable as a Swift
    // constant on this SDK ("structure not supported" — a function-like macro
    // the Clang importer refuses), so its value is inlined here (MAXPATHLEN
    // is the POSIX-standard 1024).
    private static let maxPathSize = 4 * 1024

    private static func generation(_ info: kinfo_proc) -> SocProcessGeneration? {
        let process = info.kp_proc
        let start = process.p_un.__p_starttime
        guard process.p_pid > 0, start.tv_sec > 0, (0..<1_000_000).contains(start.tv_usec) else { return nil }
        return SocProcessGeneration(
            id: SocProcessID(pid: process.p_pid, startSeconds: Int64(start.tv_sec), startMicroseconds: start.tv_usec),
            realUID: info.kp_eproc.e_pcred.p_ruid, effectiveUID: info.kp_eproc.e_ucred.cr_uid,
            isSystem: process.p_flag & (P_SYSTEM | P_SUGID) != 0)
    }

    static func lookup(_ pid: Int32) -> SocProcessLookup {
        guard pid > 0 else { return .indeterminate(nil) }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        let stride = MemoryLayout<kinfo_proc>.stride
        var size = stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else {
            let error = errno
            return error == ESRCH ? corroborateAbsence(pid, sysctlError: error) : .indeterminate(error)
        }
        if size == 0 { return corroborateAbsence(pid, sysctlError: nil) }
        guard size == stride, let process = generation(info), process.id.pid == pid else { return .indeterminate(nil) }
        return .known(process)
    }

    private static func corroborateAbsence(_ pid: Int32, sysctlError: Int32?) -> SocProcessLookup {
        // Recheck with libproc. A short read or a permission error cannot confirm disappearance.
        var info = proc_bsdinfo()
        errno = 0
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        let error = errno
        if bytes == 0 && error == ESRCH { return .absent }
        return .indeterminate(bytes == 0 && error != 0 ? error : sysctlError)
    }

    /// nil indicates an unreadable table. A readable table omits malformed or ambiguous PIDs.
    static func bulkGenerations() -> [Int32: SocProcessGeneration]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0, size % stride == 0 else { return nil }
            var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
            let capacity = size
            let status = table.withUnsafeMutableBytes { sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }
            if status == -1, errno == ENOMEM { continue }
            guard status == 0, size > 0, size <= capacity, size % stride == 0 else { return nil }
            var result: [Int32: SocProcessGeneration] = [:]
            var seen: Set<Int32> = []
            for info in table.prefix(size / stride) {
                let pid = info.kp_proc.p_pid
                if seen.insert(pid).inserted {
                    result[pid] = generation(info)
                } else {
                    result[pid] = nil
                }
            }
            return result
        }
        return nil
    }

    /// Keep path, owner and application discovery inside the generation check. Re-read
    /// the executable because exec can replace it without a new PID.
    static func inspect(_ id: SocProcessID,
                        applicationEvidence: ((SocProcessID, String) -> (any SocNativeApplicationHandle)?)? = nil)
        -> SocProcessInspection? {
        guard case .known(let before) = lookup(id.pid), before.id == id else { return nil }
        let executable = path(for: id.pid)
        let owner = userName(uid: before.effectiveUID)
        let caller = SocActionPolicy.Caller(pid: getpid(), realUID: getuid(), effectiveUID: geteuid())
        let app = executable.flatMap { path in
            SocActionPolicy.ownsInstance(sample: id, current: before, caller: caller) ? applicationEvidence?(id, path) : nil
        }
        guard path(for: id.pid) == executable, lookup(id.pid) == .known(before) else { return nil }
        return SocActionPolicy.nativeInspection(sample: id, current: before, caller: caller,
                                               detail: ProcDetail(path: executable, owner: owner), application: app)
    }

    /// Fetches path + owner for `pid`. Never throws; every field degrades to nil independently
    /// rather than failing the whole call. Synchronous: call off the main actor.
    static func detail(pid: Int32, pathOf: (Int32) -> String? = { path(for: $0) },
                       ownerOf: (Int32) -> String? = { owner(for: $0) }) -> ProcDetail {
        ProcDetail(path: pathOf(pid), owner: ownerOf(pid))
    }

    static func path(for pid: Int32) -> String? {
        var buffer = [Int8](repeating: 0, count: maxPathSize)
        let n = proc_pidpath(pid, &buffer, UInt32(maxPathSize))
        guard n > 0 else { return nil }
        return String(nulTerminated: buffer)
    }

    /// Owner via `sysctl(KERN_PROC_PID)` → effective uid → passwd name. Unlike
    /// `proc_pidinfo(PROC_PIDTASKINFO)` this works for other users' processes.
    static func owner(for pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return userName(uid: info.kp_eproc.e_ucred.cr_uid)
    }

    /// passwd name for `uid`, or the numeric uid when there is no entry.
    static func userName(uid: uid_t) -> String {
        var bufSize = 1024
        while true {
            var pw = passwd()
            var result: UnsafeMutablePointer<passwd>? = nil
            var buffer = [Int8](repeating: 0, count: bufSize)
            let rc = getpwuid_r(uid, &pw, &buffer, bufSize, &result)
            if rc == ERANGE, bufSize < 16 * 1024 {
                bufSize *= 2
                continue
            }
            if rc == 0, result != nil { return String(cString: pw.pw_name) }
            return "\(uid)"
        }
    }

    /// Result of one `kill(2)` attempt.
    enum SignalResult: Equatable { case sent, gone, notPermitted, refused, failed }
    /// Result of the whole signal flow (reuse guard, kill, privileged retry).
    enum SignalOutcome: Equatable { case sent, gone, cancelled, failed }

    /// Never signals pid <= 1: kill(0) hits the caller's process group, pid 1 is launchd.
    static func sendSignal(_ sig: Int32, to pid: Int32,
                           syscall: (Int32, Int32) -> (status: Int32, error: Int32) = { pid, sig in
                               let status = kill(pid, sig)
                               return (status, errno)
                           }) -> SignalResult {
        guard pid > 1 else { return .refused }
        let result = syscall(pid, sig)
        if result.status == 0 { return .sent }
        switch result.error {
        case ESRCH: return .gone
        case EPERM: return .notPermitted
        default: return .failed
        }
    }

    /// Shell command for the privileged retry; the pid is an Int32 so nothing needs quoting.
    static func privilegedSignalCommand(_ sig: Int32, pid: Int32) -> String? {
        guard pid > 1 else { return nil }
        return "/bin/kill -\(sig) \(pid)"
    }

    /// D13: always shows the administrator dialog (never the silent cached-sudo path of PrivilegedRunner.run).
    static func runPrompting(_ command: String) -> PrivilegedRunner.Outcome {
        let r = PrivilegedRunner.runProcess(PrivilegedRunner.osascriptInvocation(command))
        if r.exitCode == 0 { return .success }
        if PrivilegedRunner.isUserCancellation(exitCode: r.exitCode, stderr: r.stderr) { return .cancelled }
        let msg = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(msg.isEmpty ? "unknown error" : String(msg.prefix(200)))
    }

    /// Full flow, synchronous (call off the main actor): reuse guard → kill → on .notPermitted the privileged retry.
    static func signal(_ sig: Int32, pid: Int32, expectedPath: String?,
                       send: (Int32, Int32) -> SignalResult = { sendSignal($0, to: $1) },
                       pathOf: (Int32) -> String? = { path(for: $0) },
                       privileged: (String) -> PrivilegedRunner.Outcome = { runPrompting($0) }) -> SignalOutcome {
        // Pid-reuse guard (D15): the pid must still run the executable the panel was opened for.
        if let expected = expectedPath, pathOf(pid) != expected { return .gone }
        switch send(sig, pid) {
        case .sent: return .sent
        case .gone: return .gone
        case .refused, .failed: return .failed
        case .notPermitted:
            guard let cmd = privilegedSignalCommand(sig, pid: pid) else { return .failed }
            switch privileged(cmd) {
            case .success: return .sent
            case .cancelled: return .cancelled
            case .failed, .timedOut: return .failed
            }
        }
    }
}

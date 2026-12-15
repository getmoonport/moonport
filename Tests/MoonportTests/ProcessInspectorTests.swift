// Tests/MoonportTests/ProcessInspectorTests.swift
// REDESIGN-CPU: owner lookup, signal result mapping, privileged command, the signal flow with injected closures.
// All signal branches use injected evidence. The opt-in canary only reads process metadata.
import Foundation
import Darwin
import Testing
@testable import Moonport

struct ProcessInspectorTests {
    @Test func detailReadsFieldsIndependently() {
        let withPath = ProcessInspector.detail(pid: 12, pathOf: { "/examples/tool-\($0)" }, ownerOf: { _ in nil })
        let withOwner = ProcessInspector.detail(pid: 12, pathOf: { _ in nil }, ownerOf: { String($0) })
        #expect(withPath == ProcDetail(path: "/examples/tool-12", owner: nil))
        #expect(withOwner == ProcDetail(path: nil, owner: "12"))
    }

    @Test func sendSignalMapping() {
        let cases: [(Int32, Int32, ProcessInspector.SignalResult)] = [
            (0, 0, .sent), (-1, ESRCH, .gone), (-1, EPERM, .notPermitted), (-1, EINVAL, .failed)
        ]
        for (status, error, expected) in cases {
            let mapped = ProcessInspector.sendSignal(0, to: 20, syscall: { pid, sig in
                #expect(pid == 20 && sig == 0)
                return (status, error)
            })
            #expect(mapped == expected)
        }
        for pid: Int32 in [0, 1, -5] {
            #expect(ProcessInspector.sendSignal(SIGKILL, to: pid, syscall: { _, _ in
                Issue.record("refused PID reached the syscall")
                return (0, 0)
            }) == .refused)
        }
    }

    @Test func privilegedCommand() {
        #expect(ProcessInspector.privilegedSignalCommand(15, pid: 1234) == "/bin/kill -15 1234")
        #expect(ProcessInspector.privilegedSignalCommand(9, pid: 1) == nil)
        #expect(ProcessInspector.privilegedSignalCommand(9, pid: 0) == nil)
    }

    @Test func pathMismatchIsGone() {
        var sends = 0
        let r = ProcessInspector.signal(15, pid: 500, expectedPath: "/a/b",
                                        send: { _, _ in sends += 1; return .sent },
                                        pathOf: { _ in "/other" },
                                        privileged: { _ in .success })
        #expect(r == .gone)
        #expect(sends == 0, "no signal after a path change")
    }

    @Test func nilExpectedPathSkipsGuard() {
        let r = ProcessInspector.signal(15, pid: 500, expectedPath: nil,
                                        send: { _, _ in .sent },
                                        pathOf: { _ in nil },
                                        privileged: { _ in .failed("unused") })
        #expect(r == .sent)
    }

    @Test func notPermittedRetriesPrivileged() {
        func run(_ outcome: PrivilegedRunner.Outcome) -> (ProcessInspector.SignalOutcome, [String]) {
            var commands: [String] = []
            let r = ProcessInspector.signal(9, pid: 500, expectedPath: "/a",
                                            send: { _, _ in .notPermitted },
                                            pathOf: { _ in "/a" },
                                            privileged: { commands.append($0); return outcome })
            return (r, commands)
        }
        let ok = run(.success)
        #expect(ok.0 == .sent && ok.1 == ["/bin/kill -9 500"])
        #expect(run(.cancelled).0 == .cancelled)
        #expect(run(.failed("x")).0 == .failed)
    }

    @Test func otherResultsNeverPrivileged() {
        func run(_ result: ProcessInspector.SignalResult) -> (ProcessInspector.SignalOutcome, Int) {
            var calls = 0
            let r = ProcessInspector.signal(15, pid: 500, expectedPath: "/a",
                                            send: { _, _ in result },
                                            pathOf: { _ in "/a" },
                                            privileged: { _ in calls += 1; return .success })
            return (r, calls)
        }
        #expect(run(.sent) == (.sent, 0))
        #expect(run(.gone) == (.gone, 0))
        #expect(run(.refused) == (.failed, 0))
        #expect(run(.failed) == (.failed, 0))
    }

    @Test func notPermittedOnLowPidFails() {
        var calls = 0
        let r = ProcessInspector.signal(15, pid: 1, expectedPath: nil,
                                        send: { _, _ in .notPermitted },
                                        pathOf: { _ in nil },
                                        privileged: { _ in calls += 1; return .success })
        #expect(r == .failed)
        #expect(calls == 0, "no privileged command is built for pid <= 1")
    }

    private func generation(pid: Int32 = 42, usec: Int32 = 10, uid: uid_t = 501,
                            effectiveUID: uid_t = 501, system: Bool = false) -> SocProcessGeneration {
        SocProcessGeneration(id: SocProcessID(pid: pid, startSeconds: 314_159, startMicroseconds: usec),
                             realUID: uid, effectiveUID: effectiveUID, isSystem: system)
    }

    @Test func policyRequiresSameInstanceAndCurrentUserForEachCapability() {
        let current = generation()
        let caller = SocActionPolicy.Caller(pid: 99, realUID: 501, effectiveUID: 501)
        let quit = SocActionCapabilities(canQuit: true), force = SocActionCapabilities(canForce: true)
        for capabilities in [SocActionCapabilities(), quit, force, SocActionCapabilities(canQuit: true, canForce: true)] {
            #expect(SocActionPolicy.evaluate(sample: current.id, current: current, caller: caller,
                                             capabilities: capabilities) == capabilities)
        }
        for target in [generation(pid: 1), generation(pid: caller.pid), generation(uid: 0),
                       generation(effectiveUID: 502), generation(system: true)] {
            #expect(SocActionPolicy.evaluate(sample: target.id, current: target, caller: caller,
                                             capabilities: quit) == SocActionCapabilities())
        }
        #expect(SocActionPolicy.evaluate(sample: generation(usec: 11).id, current: current, caller: caller,
                                         capabilities: quit) == SocActionCapabilities())
        #expect(SocActionPolicy.evaluate(sample: nil, current: current, caller: caller,
                                         capabilities: quit) == SocActionCapabilities())
    }

    @Test func generationsMustBracketAnUnambiguousSample() {
        let one = generation(), replacement = generation(usec: 11), two = generation(pid: 43)
        let before = [42: one, 43: two] as [Int32: SocProcessGeneration]
        #expect(ProcessSampler.matchedGenerations(pids: [42, 43, 43], before: before, after: before) == [42: one])
        #expect(ProcessSampler.matchedGenerations(pids: [42, 43], before: before, after: [42: replacement]) == [:])
        #expect(ProcessSampler.matchedGenerations(pids: [42], before: nil, after: before) == [:])
        #expect(ProcessSampler.replaced(one, replacement))
        #expect(!ProcessSampler.replaced(one, nil))
    }

    @Test func aReplacementDuringSamplingCannotSupplyTheNextCPUBaseline() {
        let first = generation(), second = generation(usec: 11)
        let before = [first.id.pid: first], after = [second.id.pid: second]
        func row(_ seconds: Double) -> Parsers.PSRow {
            Parsers.PSRow(pid: first.id.pid, name: "App", cpuSeconds: seconds, memBytes: 10)
        }
        let firstBaseline = ProcessSampler.CPUBaseline(rows: [row(8)], before: before, after: before)
        #expect(firstBaseline.percent(for: row(9), before: first, after: second, elapsed: 2) == nil)
        let invalid = ProcessSampler.CPUBaseline(rows: [row(9)], before: before, after: after)
        #expect(invalid.percent(for: row(10), before: second, after: second, elapsed: 2) == nil)
        let recovered = ProcessSampler.CPUBaseline(rows: [row(10)], before: after, after: after)
        #expect(recovered.percent(for: row(11), before: second, after: second, elapsed: 2) == 50)
        let duplicate = ProcessSampler.CPUBaseline(rows: [row(9), row(10)], before: after, after: after)
        #expect(duplicate.percent(for: row(11), before: second, after: second, elapsed: 2) == nil)
    }

    @Test func bothRankingsKeepMeasuredZeroAheadOfMissing() {
        let zeros = (2...9).map { ProcEntry(name: "Measured", cpu: 0, memBytes: 0, pid: Int32($0)) }
        let rows = [ProcEntry(name: "Missing", cpu: nil, memBytes: nil, pid: 1)] + zeros.reversed()
        #expect(Array(rows.rankedByCPU().prefix(8)) == zeros)
        #expect(Array(rows.rankedByMem().prefix(8)) == zeros)
        let fixture = [
            ProcEntry(name: "Builder", cpu: 12.02, memBytes: 1024, pid: 11),
            ProcEntry(name: "Editor", cpu: 12.04, memBytes: 4096, pid: 22),
            ProcEntry(name: "Viewer", cpu: 2, memBytes: 4096, pid: 33)
        ]
        #expect(fixture.rankedByCPU().map(\.name) == ["Builder", "Editor", "Viewer"])
        #expect(fixture.rankedByMem().map(\.name) == ["Editor", "Viewer", "Builder"])
    }

    @Test func transportRechecksEvidenceAndSeparatelyVerifiesExit() async {
        let original = generation(), replacement = generation(usec: 11)
        let target = SocActionTarget.fixture(UUID())
        let expected = SocProcessInspection(id: original.id, detail: ProcDetail(path: "/examples/app", owner: "501"),
                                            verifiedPath: "/examples/app", generation: original,
                                            capabilities: SocActionCapabilities(canQuit: true, canForce: true), target: target)
        func transport(_ current: SocProcessInspection?, _ lookup: SocProcessLookup) -> SocActionTransport {
            SocActionTransport(mode: .fixture, inspect: { _ in current }, send: { action, handle in
                #expect(handle == target)
                return action == .quit ? .sent : .refused
            }, verify: { _ in lookup })
        }
        let live = transport(expected, .known(original))
        #expect(await live.request(.quit, original: expected) == .sent)
        #expect(await live.request(.force, original: expected) == .cancelled)
        #expect(await live.request(.force, original: expected, confirmed: true) == .refused)
        #expect(live.verifyExit(of: original.id) == .stillPresent)
        #expect(await transport(nil, .absent).request(.quit, original: expected) == .stale)
        #expect(transport(nil, .absent).verifyExit(of: original.id) == .exited)
        #expect(transport(nil, .known(replacement)).verifyExit(of: original.id) == .exited)
        #expect(transport(nil, .indeterminate(EACCES)).verifyExit(of: original.id) == .unreadable(EACCES))
        let revoked = SocProcessInspection(id: original.id, detail: expected.detail, verifiedPath: expected.verifiedPath,
                                          generation: original, capabilities: SocActionCapabilities(canForce: true), target: target)
        #expect(await transport(revoked, .known(original)).request(.quit, original: expected) == .permissionDenied)
        let native = SocActionTransport(mode: .native, inspect: { _ in expected }, send: { _, _ in
            Issue.record("fixture evidence reached native dispatch")
            return .refused
        }, verify: { _ in .absent })
        #expect(native.inspect(original.id) == nil)
        #expect(await native.request(.quit, original: expected) == .permissionDenied)
    }

    private struct Application: SocNativeApplicationHandle {
        let identity: SocNativeLaunchIdentity
        func matches(_ other: any SocNativeApplicationHandle) -> Bool {
            (other as? Self)?.identity == identity
        }
    }

    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var actions: [SocAction] = []

        var recorded: [SocAction] { lock.withLock { actions } }

        func append(_ action: SocAction) {
            lock.withLock { actions.append(action) }
        }
    }

    private func nativeInspection(_ current: SocProcessGeneration, path: String = "/examples/app",
                                  bundle: String = "test.app", launch: Double = 314_159, hash: UInt8 = 10,
                                  hasApplication: Bool = true) -> SocProcessInspection {
        let identity = SocNativeLaunchIdentity(executable: path, launchedAt: Date(timeIntervalSince1970: launch),
                                               bundle: URL(fileURLWithPath: "/Applications/Test.app"),
                                               bundleIdentifier: bundle, signingIdentifier: bundle, codeHash: Data([hash]))
        return SocActionPolicy.nativeInspection(sample: current.id, current: current,
                                                caller: .init(pid: 99, realUID: 501, effectiveUID: 501),
                                                detail: ProcDetail(path: path, owner: "fixture"),
                                                application: hasApplication ? Application(identity: identity) : nil)
    }

    @Test(arguments: [SocAction.quit, .force])
    func cancellationDuringFinalValidationPreventsDispatch(action: SocAction) async {
        let expected = nativeInspection(generation())
        let (validation, began) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let transport = SocActionTransport(mode: .native, inspect: { _ in
            began.yield(())
            guard release.wait(timeout: .now() + 5) == .success else {
                Issue.record("Timed out waiting to cancel the request")
                return nil
            }
            return expected
        }, send: { _, _ in
            Issue.record("cancelled request reached dispatch")
            return .sent
        }, verify: { _ in .absent })
        let request = Task { await transport.request(action, original: expected, confirmed: true) }
        var iterator = validation.makeAsyncIterator()
        _ = await iterator.next()
        request.cancel()
        release.signal()
        #expect(await request.value == .cancelled)
        began.finish()
    }

    @Test @MainActor func nativeRequestEligibilityAndOutcomes() async {
        let generation = generation()
        let original = nativeInspection(generation)
        #expect(original.canQuit && original.canForce)
        let requests = Requests()
        let accepted = SocActionTransport(mode: .native, inspect: { _ in
            #expect(!Thread.isMainThread)
            return original
        }, send: { action, target in
            #expect(!Thread.isMainThread)
            #expect(target == original.target)
            requests.append(action)
            return .sent
        }, verify: { _ in .known(generation) })
        #expect(await accepted.request(.quit, original: original) == .sent)
        #expect(await accepted.request(.force, original: original) == .cancelled)
        #expect(requests.recorded == [.quit])
        #expect(await accepted.request(.force, original: original, confirmed: true) == .sent)
        #expect(requests.recorded == [.quit, .force])
        #expect(accepted.verifyExit(of: original.id) == .stillPresent)
        for (lookup, result) in [(SocProcessLookup.indeterminate(nil), SocActionOutcome.unreadable(nil)),
                                 (.absent, .exited), (.known(self.generation(usec: 11)), .exited)] {
            let transport = SocActionTransport(mode: .native, inspect: { _ in original },
                                               send: { _, _ in .refused }, verify: { _ in lookup })
            #expect(await transport.request(.quit, original: original) == .refused)
            #expect(transport.verifyExit(of: original.id) == result)
        }
    }

    @Test func nativeRequestRequiresOriginalEvidenceAtDispatch() async {
        let generation = generation()
        let original = nativeInspection(generation)
        let cases: [(SocProcessInspection?, SocActionOutcome)] = [
            (nil, .stale),
            (nativeInspection(self.generation(usec: 11)), .stale),
            (nativeInspection(self.generation(uid: 502)), .stale),
            (nativeInspection(self.generation(system: true)), .stale),
            (nativeInspection(generation, path: "/examples/replaced"), .stale),
            (nativeInspection(generation, hash: 20), .stale),
            (nativeInspection(generation, bundle: "test.replaced"), .stale),
            (nativeInspection(generation, launch: 314_160), .stale),
            (nativeInspection(generation, hasApplication: false), .permissionDenied)
        ]
        for (current, outcome) in cases {
            let transport = SocActionTransport(mode: .native, inspect: { _ in current }, send: { _, _ in
                Issue.record("replaced or unauthorized application reached dispatch")
                return .refused
            }, verify: { _ in .indeterminate(nil) })
            #expect(await transport.request(.quit, original: original) == outcome)
        }
    }
}

extension SerialTests {
    struct SocIdentityCanary {
        private struct ReadTiming {
            let elapsed: UInt64
            let threadCPU: UInt64

            static func measure<Value>(_ read: () -> Value) -> (Value, Self) {
                let threadStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let start = DispatchTime.now().uptimeNanoseconds
                let value = read()
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                let threadCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - threadStart
                return (value, Self(elapsed: elapsed, threadCPU: threadCPU))
            }
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
        func liveCanarySocIdentity() async throws {
            let pid = getpid()
            let (beforeRead, beforeTime) = ReadTiming.measure { ProcessInspector.bulkGenerations() }
            let before = try #require(beforeRead)
            guard case .known(let current) = ProcessInspector.lookup(pid) else {
                Issue.record("KERN_PROC_PID could not verify the test runner")
                return
            }
            let inspection = try #require(ProcessInspector.inspect(current.id))
            let ps = Process(), output = Pipe()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-p", String(pid), "-o", "pid=,uid=,lstart="]
            ps.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, value in value }
            ps.standardOutput = output
            try ps.run()
            let childPID = ps.processIdentifier
            let data = output.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            #expect(ps.terminationStatus == 0)
            let childLookup = ProcessInspector.lookup(childPID)
            print("SoC lookup for reaped ps child: \(childLookup)")
            #expect(childLookup == .absent)
            let fields = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
            let psStart = try #require(formatter.date(from: fields.dropFirst(2).joined(separator: " ")))
            let (afterRead, afterTime) = ReadTiming.measure { ProcessInspector.bulkGenerations() }
            let after = try #require(afterRead)
            print("SoC bulk generations before elapsed=\(beforeTime.elapsed) ns threadCPU=\(beforeTime.threadCPU) ns verified=\(before.count)")
            print("SoC bulk generations after elapsed=\(afterTime.elapsed) ns threadCPU=\(afterTime.threadCPU) ns verified=\(after.count)")
            print("SoC bulk generations pair elapsed=\(beforeTime.elapsed + afterTime.elapsed) ns threadCPU=\(beforeTime.threadCPU + afterTime.threadCPU) ns verified=\(before.count + after.count)")
            let pathMatches = inspection.verifiedPath != nil && inspection.verifiedPath == ProcessInspector.path(for: pid)
            let ownerMatches = inspection.detail.owner == ProcessInspector.userName(uid: geteuid())
            print("SoC identity pid=\(pid) start=\(current.id.startSeconds).\(current.id.startMicroseconds) realUID=\(current.realUID) effectiveUID=\(current.effectiveUID) pathMatches=\(pathMatches) ownerMatches=\(ownerMatches)")
            #expect(before[pid] == current && after[pid] == current && inspection.generation == current)
            #expect(current.id.pid == pid && current.realUID == getuid() && current.effectiveUID == geteuid())
            #expect(fields.first == Substring(String(pid)) && fields.dropFirst().first == Substring(String(geteuid())))
            #expect(psStart.timeIntervalSince1970 == Double(current.id.startSeconds))
            #expect(pathMatches && ownerMatches && !inspection.canQuit && !inspection.canForce)
            let sampler = ProcessSampler()
            let sampleStart = DispatchTime.now().uptimeNanoseconds
            let sample = await sampler.sample()
            let sampleElapsed = DispatchTime.now().uptimeNanoseconds - sampleStart
            let verified = sample.filter { $0.instance != nil }.count
            print("SoC first sample elapsed=\(sampleElapsed) ns verified=\(verified) missing=\(sample.count - verified)")
            #expect(sample.contains { $0.instance == current.id })
            let candidates = after.values.filter {
                $0.id.pid > 1 && $0.id.pid != pid && !$0.isSystem && $0.realUID == getuid() && $0.effectiveUID == geteuid()
            }
            let inspected = candidates.compactMap { SocNativeActions.transport.inspect($0.id) }
            let quit = inspected.filter(\.canQuit).count
            let force = inspected.filter(\.canForce).count
            let both = inspected.filter { $0.canQuit && $0.canForce }.count
            print("SoC native eligibility callerUnsandboxed=\(SocNativeActions.isUnsandboxedCaller()) candidates=\(candidates.count) inspected=\(inspected.count) quit=\(quit) force=\(force) both=\(both)")
            #expect(quit == both && force == both)
            #expect(both > 0, "Native positive control unverified: no eligible running application was found")
        }
    }
}

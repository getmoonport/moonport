// Tests/MoonportTests/ReaderStatusIPhoneTests.swift
// READER-STATUS-IPHONE: pure iPhone reader mappings and the model's attempt record. Temp paths only, never ~/Library/Application Support/Moonport; the default transport is never started here.
import Foundation
import Testing
@testable import Moonport

struct ReaderStatusIPhoneTests {
    let utc = TimeZone(identifier: "UTC")!
    let t = Date(timeIntervalSince1970: 1_765_000_000)
    let p = MobileDeviceTransport.frameworkPath
    let time = "2025-12-06 05:46:40"

    func attempt(_ r: Result<IPhoneReadDiagnostics, IPhoneReadError>, facts: IPhoneReaderFacts? = nil,
                 link: IPhoneLink = .usb) -> IPhoneSnapshotAttempt {
        IPhoneSnapshotAttempt(at: t, link: link, facts: facts, result: r)
    }

    func rows(_ a: IPhoneSnapshotAttempt?, discovery: IPhoneDiscoveryState = .subscribed(code: 0),
              usb: Int = 1) -> [ReaderStatusLine] {
        ReaderStatusIPhone.lines(framework: .success([]), discovery: discovery, usb: usb, wifi: 0, attempt: a, timeZone: utc)
    }

    func line(_ id: ReaderID, _ status: ReaderStatus, _ reading: String? = nil) -> ReaderStatusLine {
        ReaderStatusLine(reader: id, status: status, reading: reading)
    }

    @Test func timeTextIsLocalClockTime() {
        #expect(ReaderStatusIPhone.timeText(t, timeZone: utc) == time)
    }

    @Test func frameworkLine() {
        let f = ReaderStatusIPhone.frameworkLine
        #expect(f(.success([])) == line(.iphoneFramework, .ok))
        #expect(f(.success(["AFCRemovePath"])) == line(.iphoneFramework, .ok, "optional absent: AFCRemovePath"))
        let lib = ReaderReason.libraryNotLoaded(path: p, dlerror: "x")
        #expect(f(.failure(lib)) == line(.iphoneFramework, .failed(lib)))
        let two = ReaderReason.joined([.symbolMissing(library: p, symbol: "AMDeviceConnect"),
                                       .symbolMissing(library: p, symbol: "AFCFileRefClose")])
        let l = f(.failure(two))
        #expect(l == line(.iphoneFramework, .failed(two)))
        #expect(l.status.reason?.text.contains("dlsym AMDeviceConnect not found in ") == true)
        #expect(l.status.reason?.text.contains(" | ") == true)
    }

    @Test func discoveryLine() {
        let d = ReaderStatusIPhone.discoveryLine
        let prereq = line(.iphoneDiscovery, .failed(.prerequisiteFailed(reader: .iphoneFramework)))
        for s in [IPhoneDiscoveryState.modelNotStarted, .pending, .subscribed(code: 0)] {
            #expect(d(s, .failed(.nullResult(call: "x")), 0, 0) == prereq)
        }
        func na(_ why: String) -> ReaderStatusLine {
            line(.iphoneDiscovery, .notApplicable(.notRun(what: "device discovery", why: why)))
        }
        #expect(d(.modelNotStarted, .ok, 0, 0) == na("iPhone model not started"))
        #expect(d(.outsideAppBundle, .ok, 0, 0) == na("not the app bundle id"))
        #expect(d(.pending, .ok, 0, 0) == na("subscription not answered yet"))
        #expect(d(.subscribed(code: -1), .ok, 0, 0)
                == line(.iphoneDiscovery, .failed(.callFailed(call: "AMDeviceNotificationSubscribe", code: -1))))
        #expect(d(.subscribed(code: 0), .ok, 1, 2) == line(.iphoneDiscovery, .ok, "attached: USB 1, Wi-Fi 2"))
    }

    @Test func noAttemptRows() {
        func expectAll(_ l: [ReaderStatusLine], _ status: ReaderStatus) {
            #expect(l.map(\.reader) == ReaderID.iphoneOrder)
            for x in l[2...] { #expect(x.status == status && x.reading == nil) }
        }
        expectAll(rows(nil, usb: 0), .notApplicable(.empty(what: "attached iPhone")))
        expectAll(rows(nil), .notApplicable(.notRun(what: "snapshot read", why: "no read finished yet")))
        expectAll(rows(nil, discovery: .pending),
                  .notApplicable(.notRun(what: "device discovery", why: "subscription not answered yet")))
        let bad = rows(nil, discovery: .subscribed(code: 5))
        #expect(bad.map(\.reader) == ReaderID.iphoneOrder)
        #expect(bad[1].status == .failed(.callFailed(call: "AMDeviceNotificationSubscribe", code: 5)))
        #expect(bad[2].status == .failed(.prerequisiteFailed(reader: .iphoneDiscovery)))
        #expect(bad[3].status == .failed(.prerequisiteFailed(reader: .iphoneSession)))
        #expect(bad[4].status == .failed(.prerequisiteFailed(reader: .iphoneSession)))
        let fw = ReaderReason.libraryNotLoaded(path: p, dlerror: nil)
        let chain = ReaderStatusIPhone.lines(framework: .failure(fw), discovery: .pending, usb: 0, wifi: 0, attempt: nil)
        #expect(chain.map(\.reader) == ReaderID.iphoneOrder)
        #expect(chain[0].status == .failed(fw))
        #expect(chain[1].status == .failed(.prerequisiteFailed(reader: .iphoneFramework)))
        #expect(chain[2].status == .failed(.prerequisiteFailed(reader: .iphoneDiscovery)))
        #expect(chain[3].status == .failed(.prerequisiteFailed(reader: .iphoneSession)))
        #expect(chain[4].status == .failed(.prerequisiteFailed(reader: .iphoneSession)))
    }

    @Test func successfulAttempt() {
        let d = IPhoneReadDiagnostics(absentKeys: [], battery: IPhoneBatteryRelayRead(main: .success))
        let l = rows(attempt(.success(d), facts: IPhoneReaderFacts(productType: "iPhone17,1", osVersion: "26.1", build: "23B85")))
        #expect(l[2] == line(.iphoneSession, .ok, "USB, iPhone17,1, iOS 26.1 (23B85), " + time))
        #expect(l[3] == line(.iphoneLockdown, .ok, time))
        #expect(l[4] == line(.iphoneRelayBattery, .ok, time))
    }

    @Test func absentKeysFailLockdown() {
        let d = IPhoneReadDiagnostics(absentKeys: ["MarketingName", "DeviceEnclosureColor"],
                                      battery: IPhoneBatteryRelayRead(main: .success))
        let l = rows(attempt(.success(d)))
        #expect(l[2].status == .ok)
        #expect(l[3].status == .failed(.several([.empty(what: "lockdown key MarketingName"),
                                                 .empty(what: "lockdown key DeviceEnclosureColor")])))
    }

    @Test func batterySkipped() {
        let l = rows(attempt(.success(IPhoneReadDiagnostics(absentKeys: [], battery: nil))))
        #expect(l[4] == line(.iphoneRelayBattery,
                             .notApplicable(.notRun(what: "battery read", why: "automatic reading off")), time))
    }

    @Test func relayMainOutcomes() {
        let e = "diagnostics_relay AppleSmartBattery"
        let table: [(IPhoneRelayOutcome, ReaderReason)] = [
            (.serviceRefused(code: -402653150), .callFailed(call: "AMDeviceSecureStartService diagnostics_relay", code: -402653150)),
            (.sendFailed(code: 3), .callFailed(call: "AMDServiceConnectionSendMessage", code: 3)),
            (.receiveFailed(code: 4), .callFailed(call: "AMDServiceConnectionReceiveMessage", code: 4)),
            (.skipped, .notRun(what: e, why: "relay connection broken")),
            (.notADictionary, .unparsed(tool: e + " reply")),
            (.status("Failure"), .validationFailed(what: e, check: "Status Failure, expected Success")),
            (.status(nil), .validationFailed(what: e, check: "Status absent, expected Success")),
            (.noPayload, .empty(what: e + " payload")),
        ]
        for (outcome, reason) in table {
            let l = rows(attempt(.success(IPhoneReadDiagnostics(absentKeys: [],
                                                                battery: IPhoneBatteryRelayRead(main: outcome)))))
            #expect(l[4] == line(.iphoneRelayBattery, .failed(reason), time))
        }
    }

    @Test func perClassInReading() {
        let b = IPhoneBatteryRelayRead(main: .success, pack: .success, charger: .noPayload)
        let l = rows(attempt(.success(IPhoneReadDiagnostics(absentKeys: [], battery: b))))
        #expect(l[4] == line(.iphoneRelayBattery, .ok,
                             "AppleSmartBatteryPack ok, AppleChargerData no payload, " + time))
    }

    @Test func missingUDID() {
        let l = rows(attempt(.failure(.failed(step: "UniqueDeviceID", code: 0))))
        #expect(l[2] == line(.iphoneSession, .ok, "USB, " + time))
        #expect(l[3] == line(.iphoneLockdown, .failed(.empty(what: "lockdown key UniqueDeviceID")), time))
        #expect(l[4] == line(.iphoneRelayBattery, .failed(.prerequisiteFailed(reader: .iphoneLockdown)), time))
    }

    @Test func sessionFailures() {
        let detached = ReaderReason.notRun(what: "snapshot read", why: "device detached")
        let cases: [(IPhoneReadError, ReaderStatus)] = [
            (.needsTrust(step: "isPaired", code: 0), .notApplicable(.callFailed(call: "AMDeviceIsPaired", code: 0))),
            (.needsTrust(step: "validatePairing", code: -402653158),
             .notApplicable(.callFailed(call: "AMDeviceValidatePairing", code: -402653158))),
            (.gone, .notApplicable(detached)),
            (.unavailable, .failed(.notRun(what: "snapshot read", why: "transport job not queued"))),
            (.failed(step: "connect", code: -402653083), .failed(.callFailed(call: "AMDeviceConnect", code: -402653083))),
            (.failed(step: "startSession", code: 7), .failed(.callFailed(call: "AMDeviceStartSession", code: 7))),
            (.failed(step: "read", code: -1), .failed(.callFailed(call: "read", code: -1))),
        ]
        for (err, status) in cases {
            let l = rows(attempt(.failure(err)))
            #expect(l[2].status == status)
            let dependent: ReaderStatus
            if case .notApplicable = status { dependent = status } else { dependent = .failed(.prerequisiteFailed(reader: .iphoneSession)) }
            #expect(l[3].status == dependent && l[4].status == dependent)
            for x in l[2...] { #expect(x.reading?.hasSuffix(time) == true) }
        }
        let wifi = rows(attempt(.failure(.failed(step: "isPaired", code: 1)), link: .wifi))
        #expect(wifi[2].reading?.hasPrefix("Wi-Fi, ") == true)
    }

    @Test func relayReplyParse() {
        let table: [([String: Any]?, IPhoneRelayOutcome)] = [
            (nil, .notADictionary),
            (["Status": "Failure"], .status("Failure")),
            ([:], .status(nil)),
            (["Status": 5], .status(nil)),
            (["Status": "Success"], .noPayload),
            (["Status": "Success", "Diagnostics": ["IORegistry": [String: Any]()]], .noPayload),
            (["Status": "Bad Thing;\n"], .status("BadThing")),
        ]
        for (reply, outcome) in table {
            let r = IPhoneRelayReply.parse(reply)
            #expect(r.outcome == outcome)
            #expect(r.payload == nil)
        }
        let ok = IPhoneRelayReply.parse(["Status": "Success", "Diagnostics": ["IORegistry": ["a": 1]]])
        #expect(ok.outcome == .success)
        #expect(ok.payload?["a"] as? Int == 1)
    }

    @Test func shortTexts() {
        let table: [(IPhoneRelayOutcome, String)] = [
            (.success, "ok"), (.serviceRefused(code: -1), "service -1"), (.sendFailed(code: 3), "send 3"),
            (.receiveFailed(code: 4), "receive 4"), (.skipped, "skipped"), (.notADictionary, "no reply"),
            (.status("Failure"), "Status Failure"), (.status(nil), "Status absent"), (.noPayload, "no payload"),
        ]
        for (o, text) in table { #expect(o.shortText == text) }
    }

    @Test func tokenKeepsOnlySafeCharacters() {
        #expect(ReaderStatusIPhone.token("iPhone17,1") == "iPhone17,1")
        #expect(ReaderStatusIPhone.token("26.1") == "26.1")
        #expect(ReaderStatusIPhone.token(" ;\n") == nil)
        #expect(ReaderStatusIPhone.token(nil) == nil)
        #expect(ReaderStatusIPhone.token(String(repeating: "a", count: 30)) == String(repeating: "a", count: 24))
    }

    @Test func noIdentifierInAnyRow() {
        let udid = "UDID-SYNTHETIC-0001", name = "Synthetic Test Phone"
        let snap = IPhoneSnapshot(udid: udid, name: name, productType: "iPhone17,1", osVersion: "26.1", build: "23B85")
        let facts = IPhoneReaderFacts(snap)
        let diag = IPhoneReadDiagnostics(absentKeys: ["MarketingName"],
                                         battery: IPhoneBatteryRelayRead(main: .status("Failure"), pack: .noPayload))
        let results: [Result<IPhoneReadDiagnostics, IPhoneReadError>] = [
            .success(diag), .failure(.needsTrust(step: "isPaired", code: 0)), .failure(.gone), .failure(.unavailable),
            .failure(.failed(step: "connect", code: 5)), .failure(.failed(step: "UniqueDeviceID", code: 0)),
        ]
        for r in results {
            for l in rows(attempt(r, facts: facts)) {
                let text = l.reader.rawValue + (l.status.reason?.text ?? "") + (l.reading ?? "")
                let leaked = text.contains(udid) || text.contains(name)
                #expect(!leaked)
                #expect(!text.contains(";"))
            }
        }
    }

    @MainActor
    private func makeModel() -> (IPhoneModel, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("md-tests-readers-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m = IPhoneModel(store: IPhoneStore(url: dir.appendingPathComponent("iphones.json")),
                            archiveRoot: dir.appendingPathComponent("archive"),
                            oldDefaultArchiveRoot: dir.appendingPathComponent("archive-old"),
                            logTypeStore: IPhoneLogTypeStore(url: dir.appendingPathComponent(IPhoneLogTypeStore.fileName)))
        return (m, dir)
    }

    @Test @MainActor func modelRecordsTheLastAttempt() {
        let (m, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = IPhoneHandle(raw: 11)
        m.handle(.attached(u, .usb))
        m.apply(.failure(.needsTrust(step: "isPaired", code: 0)), for: u, trigger: .user)
        #expect(m.pendingStatus[u] == .needsTrust)
        var l = m.readerStatusLines(timeZone: utc)
        #expect(l[2].status == .notApplicable(.callFailed(call: "AMDeviceIsPaired", code: 0)))
        #expect(l[2].reading?.hasPrefix("USB, ") == true)

        m.apply(.failure(.failed(step: "connect", code: -402653083)), for: u, trigger: .user)
        #expect(m.pendingStatus[u] == .readFailed(L.iphoneStatusFailed))
        l = m.readerStatusLines(timeZone: utc)
        #expect(l[2].status == .failed(.callFailed(call: "AMDeviceConnect", code: -402653083)))

        let snap = IPhoneSnapshot(udid: "x", name: "t", productType: "iPhone17,1", osVersion: "26.1", build: "23B85",
                                  diagnostics: IPhoneReadDiagnostics(absentKeys: ["DeviceEnclosureColor"],
                                                                     battery: IPhoneBatteryRelayRead(main: .success)))
        m.apply(.success(snap), for: u, trigger: .user)
        l = m.readerStatusLines(timeZone: utc)
        #expect(l[2].status == .ok)
        #expect(l[2].reading?.hasPrefix("USB, iPhone17,1, iOS 26.1 (23B85), ") == true)
        #expect(l[3].status == .failed(.empty(what: "lockdown key DeviceEnclosureColor")))
        #expect(l[4].status == .ok)

        m.apply(.failure(.gone), for: IPhoneHandle(raw: 99), trigger: .user)
        #expect(m.readerStatusLines(timeZone: utc) == l)
    }

    @Test @MainActor func modelNotStartedWithoutAttempt() {
        let (m, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let l = m.readerStatusLines(timeZone: utc)
        #expect(l.map(\.reader) == ReaderID.iphoneOrder)
        if MobileDeviceTransport.shared.isAvailable {
            let na = ReaderStatus.notApplicable(.notRun(what: "device discovery", why: "iPhone model not started"))
            #expect(l[1].status == na)
            #expect(l[2].status == na)
        } else {
            #expect(l[0].status.reason != nil)
            #expect(l[1].status == .failed(.prerequisiteFailed(reader: .iphoneFramework)))
        }
    }
}

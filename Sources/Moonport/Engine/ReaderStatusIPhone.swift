// Engine/ReaderStatusIPhone.swift
// READER-STATUS-IPHONE: the iPhone readers' identifiers, order and pure mappings, and the codes the transport keeps for
// them. Rows carry step, function, key and entry names, Int32 codes, the link, model-level facts and times only, never
// a device identifier, name or lockdown value (rule identifier-mask). Covered by Tests/MoonportTests.
import Foundation

extension ReaderID {
    static let iphoneFramework = ReaderID("iphone.framework")
    static let iphoneDiscovery = ReaderID("iphone.discovery")
    static let iphoneSession = ReaderID("iphone.session")
    static let iphoneLockdown = ReaderID("iphone.lockdown")
    static let iphoneRelayBattery = ReaderID("iphone.relay.battery")

    /// Report order of the iPhone rows. They render after the Mac rows (`macOrder`), under their own sub-heading.
    static let iphoneOrder: [ReaderID] = [.iphoneFramework, .iphoneDiscovery, .iphoneSession, .iphoneLockdown,
                                          .iphoneRelayBattery]
}

/// What one diagnostics_relay request came back with. Codes and a sanitised Status word only.
enum IPhoneRelayOutcome: Error, Equatable, Sendable {
    case success
    /// `AMDeviceSecureStartService` for diagnostics_relay returned `code` (0 when it gave no connection object).
    case serviceRefused(code: Int32)
    case sendFailed(code: Int32)
    case receiveFailed(code: Int32)
    /// An earlier request on the same connection failed, so this one was not sent.
    case skipped
    /// The reply was missing or not a dictionary.
    case notADictionary
    /// `Status` was not `Success`: the sanitised word, nil when absent or not a string.
    case status(String?)
    /// `Status` Success without a non-empty `Diagnostics.IORegistry`.
    case noPayload

    /// Short form for a reading.
    var shortText: String {
        switch self {
        case .success: return "ok"
        case .serviceRefused(let c): return "service \(c)"
        case .sendFailed(let c): return "send \(c)"
        case .receiveFailed(let c): return "receive \(c)"
        case .skipped: return "skipped"
        case .notADictionary: return "no reply"
        case .status(let s): return "Status \(s ?? "absent")"
        case .noPayload: return "no payload"
        }
    }
}

/// One relay reply as a read sees it: the payload (non-nil only for `.success`) and the outcome.
/// Not Sendable (holds the reply dictionary): transport thread only.
struct IPhoneRelayReply {
    let payload: [String: Any]?
    let outcome: IPhoneRelayOutcome

    /// Pure. Accepts exactly what `IPhoneData.relayPayload` accepted: Status "Success" and a non-empty
    /// `Diagnostics.IORegistry` dictionary.
    static func parse(_ reply: [String: Any]?) -> IPhoneRelayReply {
        guard let reply else { return IPhoneRelayReply(payload: nil, outcome: .notADictionary) }
        guard reply["Status"] as? String == "Success" else {
            return IPhoneRelayReply(payload: nil, outcome: .status(ReaderStatusIPhone.token(reply["Status"] as? String)))
        }
        guard let payload = (reply["Diagnostics"] as? [String: Any])?["IORegistry"] as? [String: Any], !payload.isEmpty
        else { return IPhoneRelayReply(payload: nil, outcome: .noPayload) }
        return IPhoneRelayReply(payload: payload, outcome: .success)
    }
}

/// The battery relay requests of one read: the `AppleSmartBattery` entry and, only when it lacked the live keys,
/// the `AppleSmartBatteryPack` and `AppleChargerData` class nodes.
struct IPhoneBatteryRelayRead: Equatable, Sendable {
    var main: IPhoneRelayOutcome
    var pack: IPhoneRelayOutcome? = nil
    var charger: IPhoneRelayOutcome? = nil
}

/// What a snapshot read noticed besides its values. Key names and outcomes only.
struct IPhoneReadDiagnostics: Equatable, Sendable {
    /// Optional lockdown keys that came back absent, or not a non-blank string, in read order.
    var absentKeys: [String] = []
    /// nil when the read skipped the battery on purpose (`includeBattery` false).
    var battery: IPhoneBatteryRelayRead? = nil
}

/// Model-level facts of the phone an attempt was for. Not identifiers (rule identifier-mask).
struct IPhoneReaderFacts: Equatable, Sendable {
    var productType: String?
    var osVersion: String?
    var build: String?

    init(productType: String?, osVersion: String?, build: String?) {
        self.productType = productType
        self.osVersion = osVersion
        self.build = build
    }

    init?(_ snap: IPhoneSnapshot?) {
        guard let snap else { return nil }
        self.init(productType: snap.productType, osVersion: snap.osVersion, build: snap.build)
    }
}

/// The last snapshot read `IPhoneModel.apply` acted on. Memory only.
struct IPhoneSnapshotAttempt: Equatable, Sendable {
    let at: Date
    let link: IPhoneLink
    let facts: IPhoneReaderFacts?
    let result: Result<IPhoneReadDiagnostics, IPhoneReadError>
}

/// Device discovery as the report sees it.
enum IPhoneDiscoveryState: Equatable, Sendable {
    /// `IPhoneModel.start()` has not run yet (it runs when the welcome window closes).
    case modelNotStarted
    /// Not the installed app's bundle id: the live transport is never started (`IPhoneModel.startsLiveTransport`).
    case outsideAppBundle
    /// Started, the subscription has not returned yet.
    case pending
    /// The latest `AMDeviceNotificationSubscribe` return code.
    case subscribed(code: Int32)
}

enum ReaderStatusIPhone {
    /// Pure. The five iPhone rows in `ReaderID.iphoneOrder`.
    static func lines(framework: Result<[String], ReaderReason>, discovery: IPhoneDiscoveryState, usb: Int, wifi: Int,
                      attempt: IPhoneSnapshotAttempt?, timeZone: TimeZone = .current) -> [ReaderStatusLine] {
        let fw = frameworkLine(framework)
        let disc = discoveryLine(discovery, framework: fw.status, usb: usb, wifi: wifi)
        return [fw, disc] + snapshotLines(attempt, discovery: disc.status, attached: usb + wifi, timeZone: timeZone)
    }

    /// Pure. `.success` carries the absent optional symbols.
    static func frameworkLine(_ load: Result<[String], ReaderReason>) -> ReaderStatusLine {
        switch load {
        case .success(let optionalMissing):
            return ReaderStatusLine(reader: .iphoneFramework, status: .ok,
                                    reading: optionalMissing.isEmpty ? nil
                                        : "optional absent: " + optionalMissing.joined(separator: ", "))
        case .failure(let reason):
            return ReaderStatusLine(reader: .iphoneFramework, status: .failed(reason))
        }
    }

    /// Pure.
    static func discoveryLine(_ state: IPhoneDiscoveryState, framework: ReaderStatus, usb: Int, wifi: Int) -> ReaderStatusLine {
        let id = ReaderID.iphoneDiscovery
        guard framework == .ok else {
            return ReaderStatusLine(reader: id, status: .failed(.prerequisiteFailed(reader: .iphoneFramework)))
        }
        switch state {
        case .modelNotStarted:
            return ReaderStatusLine(reader: id, status: .notApplicable(.notRun(what: "device discovery", why: "iPhone model not started")))
        case .outsideAppBundle:
            return ReaderStatusLine(reader: id, status: .notApplicable(.notRun(what: "device discovery", why: "not the app bundle id")))
        case .pending:
            return ReaderStatusLine(reader: id, status: .notApplicable(.notRun(what: "device discovery", why: "subscription not answered yet")))
        case .subscribed(let code) where code != 0:
            return ReaderStatusLine(reader: id, status: .failed(.callFailed(call: "AMDeviceNotificationSubscribe", code: code)))
        case .subscribed:
            return ReaderStatusLine(reader: id, status: .ok, reading: "attached: USB \(usb), Wi-Fi \(wifi)")
        }
    }

    /// Pure. `iphone.session`, `iphone.lockdown`, `iphone.relay.battery` from the last attempt; without one, from the
    /// discovery row's status and the attached count.
    static func snapshotLines(_ attempt: IPhoneSnapshotAttempt?, discovery: ReaderStatus, attached: Int,
                              timeZone: TimeZone) -> [ReaderStatusLine] {
        guard let attempt else {
            let session: ReaderStatus
            switch discovery {
            case .failed: session = .failed(.prerequisiteFailed(reader: .iphoneDiscovery))
            case .notApplicable(let r): session = .notApplicable(r)
            case .ok:
                session = .notApplicable(attached == 0 ? .empty(what: "attached iPhone")
                                                       : .notRun(what: "snapshot read", why: "no read finished yet"))
            }
            return [ReaderStatusLine(reader: .iphoneSession, status: session)] + dependentLines(of: session, reading: nil)
        }
        let time = timeText(attempt.at, timeZone: timeZone)
        let sessionReading = ([linkText(attempt.link)] + [factsText(attempt.facts)].compactMap { $0 } + [time])
            .joined(separator: ", ")
        switch attempt.result {
        case .success(let d):
            let lockdown: ReaderStatus = d.absentKeys.isEmpty
                ? .ok : .failed(.joined(d.absentKeys.map { .empty(what: "lockdown key \($0)") }))
            return [ReaderStatusLine(reader: .iphoneSession, status: .ok, reading: sessionReading),
                    ReaderStatusLine(reader: .iphoneLockdown, status: lockdown, reading: time),
                    relayLine(d.battery, time: time)]
        case .failure(.failed(step: "UniqueDeviceID", code: _)):
            // The session steps passed; the body found no UDID (transport readSnapshot), so the relay never ran.
            return [ReaderStatusLine(reader: .iphoneSession, status: .ok, reading: sessionReading),
                    ReaderStatusLine(reader: .iphoneLockdown, status: .failed(.empty(what: "lockdown key UniqueDeviceID")),
                                     reading: time),
                    ReaderStatusLine(reader: .iphoneRelayBattery, status: .failed(.prerequisiteFailed(reader: .iphoneLockdown)),
                                     reading: time)]
        case .failure(let e):
            let session = sessionStatus(e)
            return [ReaderStatusLine(reader: .iphoneSession, status: session, reading: sessionReading)]
                + dependentLines(of: session, reading: time)
        }
    }

    /// Pure. Lockdown and relay rows under a session row that is not ok: failed → prerequisite failed (the Mac
    /// convention), not applicable → the same reason.
    static func dependentLines(of session: ReaderStatus, reading: String?) -> [ReaderStatusLine] {
        let status: ReaderStatus
        switch session {
        case .notApplicable(let r): status = .notApplicable(r)
        case .ok, .failed: status = .failed(.prerequisiteFailed(reader: .iphoneSession))
        }
        return [ReaderStatusLine(reader: .iphoneLockdown, status: status, reading: reading),
                ReaderStatusLine(reader: .iphoneRelayBattery, status: status, reading: reading)]
    }

    /// Pure.
    static func sessionStatus(_ e: IPhoneReadError) -> ReaderStatus {
        switch e {
        case .needsTrust(let step, let code): return .notApplicable(.callFailed(call: callName(step), code: code))
        case .gone: return .notApplicable(.notRun(what: "snapshot read", why: "device detached"))
        case .unavailable: return .failed(.notRun(what: "snapshot read", why: "transport job not queued"))
        case .failed(let step, let code): return .failed(.callFailed(call: callName(step), code: code))
        }
    }

    /// Pure. The MobileDevice function behind a session step name; any other step name stays as it is.
    static func callName(_ step: String) -> String {
        switch step {
        case "connect": return "AMDeviceConnect"
        case "isPaired": return "AMDeviceIsPaired"
        case "validatePairing": return "AMDeviceValidatePairing"
        case "startSession": return "AMDeviceStartSession"
        default: return step
        }
    }

    /// Pure.
    static func relayLine(_ battery: IPhoneBatteryRelayRead?, time: String) -> ReaderStatusLine {
        guard let battery else {
            return ReaderStatusLine(reader: .iphoneRelayBattery,
                                    status: .notApplicable(.notRun(what: "battery read", why: "automatic reading off")),
                                    reading: time)
        }
        let perClass = [battery.pack.map { "AppleSmartBatteryPack \($0.shortText)" },
                        battery.charger.map { "AppleChargerData \($0.shortText)" }].compactMap { $0 }
        return ReaderStatusLine(reader: .iphoneRelayBattery, status: relayStatus(battery.main),
                                reading: (perClass + [time]).joined(separator: ", "))
    }

    /// Pure. The status of the `AppleSmartBattery` request.
    static func relayStatus(_ main: IPhoneRelayOutcome) -> ReaderStatus {
        let entry = "diagnostics_relay AppleSmartBattery"
        switch main {
        case .success: return .ok
        case .serviceRefused(let c): return .failed(.callFailed(call: "AMDeviceSecureStartService diagnostics_relay", code: c))
        case .sendFailed(let c): return .failed(.callFailed(call: "AMDServiceConnectionSendMessage", code: c))
        case .receiveFailed(let c): return .failed(.callFailed(call: "AMDServiceConnectionReceiveMessage", code: c))
        case .skipped: return .failed(.notRun(what: entry, why: "relay connection broken"))
        case .notADictionary: return .failed(.unparsed(tool: entry + " reply"))
        case .status(let s): return .failed(.validationFailed(what: entry, check: "Status \(s ?? "absent"), expected Success"))
        case .noPayload: return .failed(.empty(what: entry + " payload"))
        }
    }

    static func linkText(_ link: IPhoneLink) -> String { link == .usb ? "USB" : "Wi-Fi" }

    /// Pure. "iPhone17,1, iOS 26.1 (23B85)"; parts that are nil or empty after `token` are left out; nil when none remain.
    static func factsText(_ facts: IPhoneReaderFacts?) -> String? {
        guard let facts else { return nil }
        var parts: [String] = []
        if let p = token(facts.productType) { parts.append(p) }
        if let v = token(facts.osVersion) { parts.append("iOS " + v + (token(facts.build).map { " (\($0))" } ?? "")) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Pure. Local clock time of an attempt, "yyyy-MM-dd HH:mm:ss".
    static func timeText(_ date: Date, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    /// Pure. Text that came from the phone, reduced to ASCII letters, digits, "." and ",", at most 24 characters;
    /// nil when nothing remains.
    static func token(_ s: String?) -> String? {
        guard let s else { return nil }
        let kept = String(s.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == ",") }.prefix(24))
        return kept.isEmpty ? nil : kept
    }
}

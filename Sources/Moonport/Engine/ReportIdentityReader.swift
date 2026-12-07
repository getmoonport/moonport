// Engine/ReportIdentityReader.swift
// SHAREABLE-REPORT: reads, only when the user saves an anonymized report, the values that name the user or the
// computer. Local calls only (no DNS, no network). Memory only: never stored, logged or printed (identifier-mask).

import Foundation
import IOKit
import SystemConfiguration

enum ReportIdentityReader {
    static func current() -> ReportIdentity {
        ReportIdentity(homePath: NSHomeDirectory(), shortUserName: NSUserName(), fullUserName: NSFullUserName(),
                       computerName: SCDynamicStoreCopyComputerName(nil, nil).map { $0 as String },
                       localHostName: SCDynamicStoreCopyLocalHostName(nil).map { $0 as String },
                       hostName: kernelHostName(), macSerial: platformSerial())
    }

    private static func kernelHostName() -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard gethostname(&buf, buf.count) == 0 else { return nil }
        let s = String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return s.isEmpty ? nil : s
    }

    private static func platformSerial() -> String? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        let v = IORegistryEntryCreateCFProperty(entry, "IOPlatformSerialNumber" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s?.isEmpty ?? true) ? nil : s
    }
}

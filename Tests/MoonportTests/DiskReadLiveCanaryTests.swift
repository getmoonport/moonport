import Testing
import Foundation
@testable import Moonport

extension SerialTests {
    @MainActor struct DiskReadLiveCanaryTests {
        // Opt-in: MACDASH_LIVE=1 swift test --filter liveCanaryDiskRead. Reads only: the volume capacity keys and `df -k`.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDASH_LIVE"] == "1"))
        func liveCanaryDiskRead() async throws {
            let collector = LiveCollector()
            let d = try #require(collector.collectFast().disk)
            let skipped = collector.collectFast(readsDisk: false).disk
            let view = StorageDisk(d, lowPercent: 20)
            let supported = d.size > 0 && d.avail >= 0 && d.avail <= d.size
            let bounded = d.purgeable.map { $0 >= 0 && $0 <= d.avail } ?? true
            print("liveCanary importantKey=\(d.hasImportantAvailability) positiveTotal=\(d.size > 0) inRange=\(supported) purgeableBounded=\(bounded) skippedEqual=\(d == skipped)")
            #expect(skipped == d && bounded)
            let text = await CommandRunner.run("/bin/df", ["-k", "/System/Volumes/Data"], timeout: 10).text ?? ""
            let lines = text.split(separator: "\n")
            #expect(lines.count >= 2, "df output: \(text)")
            let cols = lines.count >= 2 ? lines[1].split(separator: " ", omittingEmptySubsequences: true) : []
            #expect(cols.count >= 4)
            let dfBlocks = cols.count >= 4 ? Int64(cols[1]) ?? 0 : 0
            let dfAvail = cols.count >= 4 ? Int64(cols[3]) ?? 0 : 0
            print("liveCanary disk size=\(d.size) avail=\(d.avail) purgeable=\(String(describing: d.purgeable)) dataUsed=\(String(describing: d.dataUsed)) sysUsed=\(String(describing: d.sysUsed)) df_blocks=\(dfBlocks) df_avail=\(dfAvail)")
            #expect(d.size > 0)
            #expect(abs(d.size - dfBlocks * 1024) <= d.size / 100)
            if d.hasImportantAvailability {
                #expect(supported && view.available == d.avail && view.fraction != nil)
                #expect(d.avail >= dfAvail * 1024 - 2_000_000_000)
            } else {
                print("liveCanary important-usage key unavailable, positive control and df availability comparison unavailable")
                #expect(d.avail == 0 && d.purgeable == nil)
                #expect(view.available == nil && view.fraction == nil && view.level == nil)
            }
        }
    }
}

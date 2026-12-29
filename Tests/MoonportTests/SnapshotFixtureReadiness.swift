import Foundation

enum SnapshotFixtureReadiness {
    @TaskLocal static var traversal: String?

    static var current: String? {
        ProcessInfo.processInfo.environment[SnapshotReadiness.environmentKey] ?? traversal
    }
}

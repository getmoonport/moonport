import Foundation
@testable import Moonport

@MainActor
struct SnapshotStorageOpacity {
    private let saved: Any?

    init() {
        saved = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[GlassTint.fixtureReduceTransparencyKey]
    }

    static func pin(state: String) {
        replace(state == "opaque")
    }

    static func replace(_ value: Any?) {
        let defaults = UserDefaults.standard
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments[GlassTint.fixtureReduceTransparencyKey] = value
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    func restore() {
        Self.replace(saved)
    }
}

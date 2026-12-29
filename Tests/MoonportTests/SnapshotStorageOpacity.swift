import Foundation
import Testing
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

extension SerialTests {
    @Suite @MainActor
    struct SnapshotStorageOpacityTests {
        private enum ScopeError: Error {
            case sentinel
        }

        @Test func pinsAndRestoresEveryInputAndExit() {
            let sibling = "SnapshotStorageOpacityTests.\(UUID().uuidString)"
            let inputs: [Bool?] = [nil, false, true]
            var count = 0
            for input in inputs {
                for (state, expectedOpacity) in [("opaque", true), ("bars", false)] {
                    for throwsOnExit in [false, true] {
                        checkScope(input: input, state: state, expectedOpacity: expectedOpacity,
                                   throwsOnExit: throwsOnExit, sibling: sibling)
                        count += 1
                    }
                }
            }
            #expect(count == 12)
        }

        private func checkScope(input: Bool?, state: String, expectedOpacity: Bool, throwsOnExit: Bool, sibling: String) {
            let defaults = UserDefaults.standard
            let domain = UserDefaults.argumentDomain
            let key = GlassTint.fixtureReduceTransparencyKey
            let original = defaults.volatileDomain(forName: domain)
            defer {
                var arguments = defaults.volatileDomain(forName: domain)
                arguments[key] = original[key]
                arguments[sibling] = original[sibling]
                defaults.setVolatileDomain(arguments, forName: domain)
            }

            var arguments = original
            arguments[key] = input
            arguments[sibling] = "before pin"
            defaults.setVolatileDomain(arguments, forName: domain)

            let incomingArgument = defaults.volatileDomain(forName: domain)[key] as? NSObject
            let incomingEffective = defaults.object(forKey: key) as? NSObject
            #expect(incomingArgument == input.map { NSNumber(value: $0) })
            let unrelated = NSDictionary(dictionary: original.filter { $0.key != key && $0.key != sibling })

            func pinAndEditSibling() {
                SnapshotStorageOpacity.pin(state: state)
                var active = defaults.volatileDomain(forName: domain)
                #expect(active[key] as? Bool == expectedOpacity)
                #expect(defaults.bool(forKey: key) == expectedOpacity)
                #expect(active[sibling] as? String == "before pin")
                #expect(NSDictionary(dictionary: active.filter { $0.key != key && $0.key != sibling }) == unrelated)
                active[sibling] = "during pin"
                defaults.setVolatileDomain(active, forName: domain)
            }

            if throwsOnExit {
                #expect(throws: ScopeError.sentinel) {
                    let cleanup = SnapshotFixtureCleanup()
                    defer { cleanup.restore() }
                    let opacity = SnapshotStorageOpacity()
                    cleanup.register { opacity.restore() }
                    pinAndEditSibling()
                    throw ScopeError.sentinel
                }
            } else {
                let opacity = SnapshotStorageOpacity()
                defer { opacity.restore() }
                pinAndEditSibling()
            }

            let restored = defaults.volatileDomain(forName: domain)
            #expect(restored[key] as? NSObject == incomingArgument)
            #expect(defaults.object(forKey: key) as? NSObject == incomingEffective)
            #expect(restored[sibling] as? String == "during pin")
            #expect(NSDictionary(dictionary: restored.filter { $0.key != key && $0.key != sibling }) == unrelated)
            print("STORAGE-OPACITY input=\(input.map { String($0) } ?? "missing") state=\(state) exit=\(throwsOnExit ? "throw" : "return")")
        }
    }
}

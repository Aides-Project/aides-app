#if DEBUG
import Foundation
import Testing
@testable import AidesServer

/// Resolve the registered workers beside the test bundle under SwiftPM.
/// Missing workers fail opted-in integration tests before the first lookup.
struct FormatWorkers: TestTrait, TestScoping {
    private final class BundleToken {}
    private let profiles: [FormatRegistration]

    init(_ profiles: FormatRegistration...) { self.profiles = profiles }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        let products = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent()
        for profile in profiles {
            try #require((try? profile.executable(in: products)) != nil,
                         "Missing or invalid \(profile.engine.rawValue) in test products")
        }
        try await FormatHost.$testDirectory.withValue(products) { try await function() }
    }
}
#endif

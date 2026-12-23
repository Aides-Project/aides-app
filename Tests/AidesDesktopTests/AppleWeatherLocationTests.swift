import AidesCore
import CryptoKit
import Foundation
import Testing
@testable import AidesDesktop

struct WeatherBinding {
    var workspace = UUID(), area = UUID(), target = UUID(), installation = UUID(), binding = UUID(), generation = UUID()
    var component = "weather", profile = "apple.weather"
    var resource = ""

    func invocation(select: Bool = false, caller: String = "view", input: ComponentJSON? = nil,
                    operation: String? = nil, mutation: Bool = false) -> AppleInvocation {
        AppleInvocation(workspace: workspace, origin: UUID(), host: nil, approver: nil, target: target, area: area,
                        project: select ? nil : UUID(), component: component, installation: installation,
                        binding: binding, generation: generation, resource: select ? "" : resource,
                        profile: profile, operation: operation ?? (select ? "selectSource" : "forecast"),
                        input: input ?? (select ? .object(["actions": .array([.string("forecast")])]) : .object([:])),
                        mutation: mutation, authorization: select, caller: caller)
    }
}

struct AppleWeatherLocationTests {
    @Test func opaqueSelectionSurvivesAuthorizedCallerChanges() throws {
        var binding = WeatherBinding()
        let key = SymmetricKey(size: .bits256)
        binding.resource = try AppleWeatherLocation.seal(WeatherFixture.place, for: binding.invocation(select: true), key: key)
        #expect(binding.resource.hasPrefix("wk1."))
        #expect(binding.resource.utf8.count < 1024)
        #expect(!binding.resource.contains(WeatherFixture.place.zone.identifier))
        for caller in ["view", "widget"] {
            #expect(try AppleWeatherLocation.open(binding.invocation(caller: caller), key: key) == WeatherFixture.place)
        }
        #expect(throws: AppleFailure.revoked) {
            try AppleWeatherLocation.open(binding.invocation(), key: SymmetricKey(size: .bits256))
        }
        for field in [\WeatherBinding.workspace, \.area, \.target, \.installation, \.binding, \.generation] {
            var changed = binding
            changed[keyPath: field] = UUID()
            #expect(throws: AppleFailure.revoked) { try AppleWeatherLocation.open(changed.invocation(), key: key) }
        }
        for field in [\WeatherBinding.component, \.profile, \.resource] {
            var changed = binding
            changed[keyPath: field] += "x"
            #expect(throws: AppleFailure.revoked) { try AppleWeatherLocation.open(changed.invocation(), key: key) }
        }
    }
}

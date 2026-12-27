import Foundation
import Testing
import AidesCore
@testable import AidesDesktop

struct ComponentSetupTests {
    let instance = UUID()
    let generation = UUID()
    let device = UUID()
    private func row(_ id: UUID, _ generation: UUID, invalid: Bool = false) -> ComponentJSON {
        .object(["id": .string(id.uuidString), "generation": .string(generation.uuidString),
                 "manifest": .object(["id": .string("example"), "name": .string("Example")]),
                 "invalid": .bool(invalid)])
    }
    private var receipt: ComponentJSON {
        .object(["installation": .string(instance.uuidString), "generation": .string(generation.uuidString)])
    }

    @Test func setupRequiresUnambiguousConfirmedGeneration() throws {
        let selected = row(instance, generation)
        let fork = row(UUID(), generation)
        let candidates = [fork, selected]
        let match = try #require(ComponentSetupTarget.resolve(receipt, in: candidates, device: device, reset: 2))
        #expect(match.matches(selected))
        #expect(!match.matches(fork))
        #expect(!match.matches(row(instance,UUID())))
        #expect(!match.matches(row(instance,generation,invalid:true)))
        #expect(ComponentSetupTarget.resolve(receipt, in: [selected, selected], device: device, reset: 2) == nil)
        #expect(ComponentSetupTarget.resolve(receipt, in: [fork], device: device, reset: 2) == nil)
        #expect(ComponentSetupTarget.resolve(.object([:]), in: candidates, device: device, reset: 2) == nil)
        #expect(ComponentSetupTarget.resolve(receipt, in: candidates, device: nil, reset: 2) == nil)
    }

    @Test func setupArtworkRequiresAnOfficialInstallation() throws {
        let package = row(instance, generation).updating("source", .string("github"))
            .updating("official", .bool(true)).updating("ownerID", .number(368857922))
            .updating("repositoryID", .number(42))
        let official = try #require(ComponentSetupTarget(package, device: device, reset: 0))
        let fork = try #require(ComponentSetupTarget(package.updating("official", .bool(false)), device: device, reset: 0))
        #expect(official.official)
        #expect(!fork.official)
    }

    @MainActor @Test func changingDeviceOrLosingConnectionInvalidatesSetup() throws {
        let workspace = Workspace(preview: true)
        workspace.deviceID = device
        let target = try #require(ComponentSetupTarget(row(instance,generation),device:device,reset:0))
        #expect(target.valid(in: workspace))
        workspace.deviceID = UUID()
        #expect(!target.valid(in: workspace))
        workspace.deviceID = device
        workspace.isConnected = false
        #expect(!target.valid(in: workspace))
    }
}

extension ComponentSetupTests {
    @Test func installationReviewSurfacesDestinationsAndProgramsWithoutDuplicatingThem() {
        let capabilities: [ComponentJSON] = [
            .object(["effects": .array([.string("read")])]),
            .object(["effects": .array([.string("outbound"), .string("create")]),
                     "destination": .string("https://example.test"), "connection": .string("account")]),
            .object(["effects": .array([.string("execute")]), "program": .string("/bin/ls")]),
            .object(["effects": .array([.string("outbound")]), "destination": .string("https://example.test")])
        ]
        let impact = ComponentImpact(capabilities)
        #expect(impact.sensitive == [L10n.text("Send data"), L10n.text("Create"), L10n.text("Execute"),
                                     "https://example.test", "account", "/bin/ls"])
    }
}

extension ComponentSetupTests {
    @Test func aConnectorAndPageSharingAnIDGetDistinctSettingsRows() {
        let entry = ComponentJSON.object(["id": .string("ledger"), "name": .string("Ledger")])
        let item = ComponentJSON.object(["id": .string(instance.uuidString), "manifest": .object([
            "connectors": .array([entry]), "views": .array([entry])])])
        let rows = ComponentSettingsEntry.list(in: item)
        let copy = ComponentSettingsEntry.list(in: item.updating("id", .string(UUID().uuidString)))
        #expect(rows.map(\.kind) == ["connector", "view"])
        #expect(Set((rows + copy).map(\.id)).count == 4)
    }
}

extension ComponentSetupTests {
    @Test func setupShowsOneLocalizedOriginAndDistinguishesOnlySameNameInstallations() throws {
        let local = row(instance, generation).updating("source", .string("local"))
        let target = try #require(ComponentSetupTarget.resolve(receipt, in: [local], device: device, reset: 0))
        #expect(target.subtitle(area: nil) == ccText("Imported package", "本地导入"))
        #expect(target.subtitle(area: "Work") == "Work")
        #expect(target.disambiguation == nil)
        let unverified = local.updating("source", .string("official"))
        #expect(ComponentSetupTarget(unverified, device: device, reset: 0)?.source == L10n.text("Community"))
        let other = row(UUID(), generation)
        let copy = try #require(ComponentSetupTarget.resolve(receipt, in: [local, other], device: device, reset: 0))
        #expect(copy.subtitle(area: "Work") == "Work\n" + String(instance.uuidString.prefix(8)))
        let samePrefix = String(instance.uuidString.dropLast()) + (instance.uuidString.last == "1" ? "2" : "1")
        let collision = other.updating("id", .string(samePrefix))
        let precise = try #require(ComponentSetupTarget.resolve(receipt, in: [local, collision], device: device, reset: 0))
        #expect(precise.disambiguation == instance.uuidString)
    }

    @MainActor @Test func importedPackageOriginNeverClaimsToBeTheWorkspaceHost() throws {
        let suite = "aides.setup-origin." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        let local = row(instance, generation).updating("source", .string("local"))
        let target = try #require(ComponentSetupTarget(local, device: device, reset: 0))
        DesktopLocalization.$shared.withValue(localization) {
            for (language, label) in [(AppLanguage.english, "Imported package"), (.simplifiedChinese, "本地导入")] {
                localization.language = language
                #expect(target.subtitle(area: nil) == label)
                #expect(local.packageOrigin == label)
                #expect(target.subtitle(area: "Coding") == "Coding")
            }
        }
    }

    @MainActor @Test func fixedActivationActionChangesWithThePreviewAndDisabledState() throws {
        let area = UUID()
        let target = try #require(ComponentSetupTarget(row(instance, generation), device: device, reset: 0))
        let title = "Repair"
        let initial = ActivationFooterAction(area: area, target: target, request: "first", title: title, disabled: false) {}
        let next = ActivationFooterAction(area: area, target: target, request: "second", title: title, disabled: false) {}
        let paused = ActivationFooterAction(area: area, target: target, request: "second", title: title, disabled: true) {}
        #expect(initial != next && next != paused)
        var value = ActivationFooterKey.defaultValue
        ActivationFooterKey.reduce(value: &value, nextValue: { initial })
        ActivationFooterKey.reduce(value: &value, nextValue: { nil })
        #expect(value == initial)
        ActivationFooterKey.reduce(value: &value, nextValue: { paused })
        #expect(value == paused)
    }
}

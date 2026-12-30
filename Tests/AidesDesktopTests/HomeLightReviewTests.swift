import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct HomeLightReviewTests {
    private let epoch = UUID()
    private let connection = UUID().uuidString
    private let installation = UUID().uuidString
    private let operations = ["devices", "light", "scene"]
    private let rows = [
        "Study|light.desk=Desk@single.v1|sensor.temp=Temperature|light.old=Legacy|preset.focus=Focus>light.desk@60",
        "Hall|light.a=Wall@hue.dim@single.v1|light.b=Ceiling@smartthings.power@single.v1",
        "Elsewhere|light.group=Group@hue.group"
    ]

    private var account: ComponentJSON {
        .object(["id": .string(connection), "installation": .string(installation), "method": .string("oauth"),
                 "entry": .string("homeassistant"), "declaration": .string("homeassistant"),
                 "origin": .string("https://homeassistant.invalid"), "serviceOperations": .array(operations.map(ComponentJSON.string))])
    }

    private var binding: ComponentJSON {
        .object(["kind": .string("connector"), "installation": .string(installation), "entry": .string("homeassistant"),
                 "enabled": .bool(true), "connection": .string(connection), "projects": .array([]),
                 "operations": .array(operations.map(ComponentJSON.string)), "resources": .array(rows.map(ComponentJSON.string))])
    }

    private var service: ServiceResourceSelection? {
        let profile = ComponentJSON.object(["id": .string("homeassistant")])
        let actions = operations.map { name in
            ComponentJSON.object(["id": .string(name), "connection": .string("homeassistant"),
                                  "resources": .array([.string("room")]),
                                  "execution": .object(["adapter": .string("host"), "profile": profile])])
        }
        let connector = ComponentJSON.object([
            "connections": .array([profile.updating("origin", account["origin"])]),
            "resources": .array([.object(["id": .string("room"), "type": .string("resource")])]),
            "operations": .array(actions)])
        return ServiceResourceSelection(connector: connector, entry: "homeassistant", installation: installation)
    }

    private func review(_ value: ComponentJSON, version: ComponentJSON? = .number(1),
                        activation: Bool = false, epoch: UUID? = nil, revision: Int = 7,
                        account: ComponentJSON? = nil) -> HomeLightReview? {
        HomeLightReview(binding: value, service: service, account: account ?? self.account, version: version,
                        activation: activation, epoch: epoch ?? self.epoch, connectionRevision: revision)
    }

    @Test func explicitSelectionEchoesOnlyTheReviewedInventoryInOrder() async throws {
        let scope = try #require(review(binding))
        #expect(scope.state == .ready)
        #expect(scope.state.showsSingleLightSetup)
        #expect(scope.targets == ["Study | light.desk=Desk@single.v1",
                                  "Hall | light.a=Wall@hue.dim@single.v1",
                                  "Hall | light.b=Ceiling@smartthings.power@single.v1"])
        var posted = [ComponentJSON]()
        let catalog = ComponentJSON.object(["homeLightTargetVersion": .number(1), "revision": .number(7),
                                            "installations": .array([])])
        let client = ComponentClient(area: UUID()) { fields in
            if fields["action"] == .string("catalog") { return catalog }
            guard fields["action"] == .string("bind"), let value = fields["binding"] else {
                Issue.record("Unexpected request")
                throw ServerError.invalidResponse
            }
            posted.append(value)
            return .object([:])
        }
        await client.refresh()
        let stored = ComponentJSON.object(["resources": .array(rows.map(ComponentJSON.string))])
        var draft = BindingDraft(existing: binding.updating("homeLightReview", stored))
        #expect(draft.confirmedHomeLights == nil && draft.value["homeLightReview"] == nil)
        for checked in [false, true, false] {
            draft.confirmedHomeLights = checked ? scope : nil
            let request = try scope.submission(draft.value, confirmed: draft.confirmedHomeLights)
            try await client.change("bind", ["binding": request], at: 7)
            let saved = try #require(posted.last)
            #expect(saved["entry"] == nil)
            #expect(saved.updating("homeLightReview", nil).updating("entry", .string("homeassistant")) == binding)
            #expect(saved["homeLightReview"] == .object([
                "version": .number(1), "entry": .string("homeassistant"),
                "resources": checked ? .array(rows.map(ComponentJSON.string)) : .array([])
            ]))
        }
        #expect(posted.count == 3)
    }

    @Test func legacyAndActivationKeepReadingWithoutCreatingControlAccess() throws {
        let unmarked = binding.updating("resources", .array([.string("Study|light.desk=Desk")]))
        let read = unmarked.updating("operations", .array([.string("devices")]))
        let markedRead = binding.updating("operations", .array([.string("devices")]))
        for version: ComponentJSON? in [nil, .bool(true), .string("1"), .number(2)] {
            #expect(review(read, version: version) == nil)
            #expect(review(binding.updating("enabled", .bool(false)), version: version) == nil)
            for value in [binding, unmarked, markedRead, unmarked.updating("operations", .array([.string("scene")]))] {
                let outdated = try #require(review(value, version: version))
                #expect(outdated.state == .updateHost && outdated.blocksSave)
                #expect(!outdated.state.showsSingleLightSetup)
                #expect(throws: ComponentActivationError.self) { try outdated.submission(value, confirmed: nil) }
            }
        }
        #expect(review(markedRead, activation: true) == nil)
        #expect(review(binding.updating("kind", .string("view"))) == nil)
        #expect(review(binding.updating("entry", .string("homehistory"))) == nil)
        let active = try #require(review(binding, activation: true))
        #expect(active.state == .readOnlyActivation && active.blocksSave)
        #expect(!active.state.showsSingleLightSetup)
        let oldActivation = try #require(review(binding, version: nil, activation: true))
        #expect(oldActivation.state == .updateHost && !oldActivation.state.showsSingleLightSetup)
        #expect(throws: ComponentActivationError.self) { try active.submission(binding, confirmed: active) }
        let legacy = try #require(review(unmarked))
        #expect(legacy.state == .unmarked)
        #expect(legacy.state.showsSingleLightSetup)
        #expect(try legacy.submission(unmarked, confirmed: nil)["homeLightReview"]?["resources"] == .array([]))
        #expect(throws: ComponentActivationError.self) { try legacy.submission(unmarked, confirmed: legacy) }
    }

    @Test func permissionAndMappingAreIndependentOfNames() throws {
        for mapping in ["", "@hue.power", "@hue.dim", "@smartthings.power", "@smartthings.dim"] {
            let line = "Zone|light.group_test=灯组测试" + mapping + "@single.v1"
            let value = binding.updating("resources", .array([.string(line)]))
            #expect(review(value)?.state == .ready)
        }
        for field in ["light.x=Lamp@hue.group", "sensor.x=Other", "preset.x=Preset", "light.x=Light@single.v1",
                      "light.x=Outlet@smartthings.temperature", "light.x=Bad@hue.dim@hue.power", "light.x="] {
            let value = binding.updating("resources", .array([.string("Room|" + field + "@single.v1")]))
            #expect(review(value)?.state == .invalidTargets)
        }
        let duplicate = binding.updating("resources", .array([.string(rows[0]), .string("Other|light.desk=Wall@single.v1")]))
        #expect(review(duplicate)?.state == .invalidTargets)
        let missingDevices = binding.updating("operations", .array([.string("light")]))
        #expect(review(missingDevices)?.state == .selectDevices)
        let denied = try #require(review(binding, account: account.updating("serviceOperations", .array([.string("devices")]))))
        #expect(denied.state == .unavailable)
        #expect(throws: ComponentActivationError.self) { try denied.submission(binding, confirmed: denied) }
    }

    @Test func editThenRevertOrReplaceLeaseNeverReusesPriorCheck() throws {
        let scope = try #require(review(binding))
        var draft = BindingDraft(existing: binding)
        let changed: [String: ComponentJSON] = [
            "projects": .array([.string(UUID().uuidString)]), "operations": .array([.string("devices"), .string("light")]),
            "resources": .array(rows.reversed().map(ComponentJSON.string)), "connection": .string(UUID().uuidString),
            "enabled": .bool(false), "version": .number(17), "area": .string(UUID().uuidString)
        ]
        for (field, replacement) in changed {
            draft.confirmedHomeLights = scope
            let previous = draft
            draft.value = draft.value.updating(field, replacement)
            #expect(draft.confirmedHomeLights == nil)
            #expect(throws: ComponentActivationError.self) { try scope.submission(draft.value, confirmed: scope) }
            if field == "resources" {
                let restored = draft.revertResourceEdit(to: previous)
                #expect(restored)
            } else { draft.value = binding }
            #expect(draft.value == binding && draft.confirmedHomeLights == nil)
        }
        for revised in [review(binding, revision: 8), review(binding, epoch: UUID()),
                        review(binding, account: account.updating("generation", .string(UUID().uuidString)))] {
            let current = try #require(revised)
            #expect(throws: ComponentActivationError.self) { try current.submission(binding, confirmed: scope) }
        }
        let row = "Study|light.cafe=Café@single.v1"
        let before = binding.updating("resources", .array([.string(row)]))
        let after = binding.updating("resources", .array([.string(row.decomposedStringWithCanonicalMapping)]))
        #expect(before == after)
        let exact = try #require(review(before))
        #expect(exact.state == .ready && !exact.matches(after))
        #expect(throws: ComponentActivationError.self) { try exact.submission(after, confirmed: exact) }
    }
}

#if DEBUG
extension HomeLightReviewTests {
    /// The optional evidence renders just the two production sections.
    /// No desktop capture, workspace, account service or device is involved.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_LIGHT_REVIEW_EVIDENCE"] != nil))
    func singleLightControlsInNarrowWindows() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_LIGHT_REVIEW_EVIDENCE"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "aides.test.lights." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        let unmarked = binding.updating("resources", .array([.string("Study|light.desk=Desk")]))
        let samples = [("ready", review(binding)), ("unmarked", review(unmarked)), ("old", review(binding, version: nil)),
                       ("activation", review(binding, activation: true))]
        try await DesktopLocalization.$shared.withValue(settings) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                settings.language = language
                let dark = language == .english
                let typography = DesktopTypography(ui: 18)
                for (label, sample) in samples {
                    let current = try #require(sample)
                    let view = VStack(alignment: .leading, spacing: 16) {
                        HomeLightResourceHelp()
                        Divider()
                        HomeLightConfirmation(review: current, confirmed: .constant(nil))
                    }
                    .padding(16).frame(width: 366, alignment: .leading)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .defaultAppStorage(defaults).desktopColors()
                    .font(typography.uiFont(.body))
                    .environment(\.desktopTypography, typography)
                    .environment(\.locale, L10n.locale)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    let host = NSHostingView(rootView: view)
                    let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                                          styleMask: .titled, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = host
                    try await Task.sleep(for: .milliseconds(140))
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    #expect(host.bounds.width <= 367 && !window.isVisible)
                    let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: image)
                    let data = try #require(image.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appending(path: label + "-" + language.rawValue + ".png"))
                }
            }
        }
    }
}
#endif

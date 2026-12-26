import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentDataPurposeEditorTests {
    private typealias Selection = ComponentDataPurposeSelection

    @MainActor private final class Host {
        let area = UUID()
        var revision = 1
        var writes = 0
        let connector = ComponentJSON.object([
            "operations": .array([.object(["id": .string("read")])]),
            "purposeUses": .object(["read": .array([.string("display"), .string("localModel"), .string("index")])])
        ])
        lazy var binding = ComponentJSON.object([
            "area": .string(area.uuidString), "id": .string(UUID().uuidString), "entry": .string("example"),
            "kind": .string("connector"), "enabled": .bool(true), "version": .number(1),
            "resources": .array([.string("folder"), .string("notes")]), "operations": .array([.string("read")])
        ])

        func client() -> ComponentClient {
            ComponentClient(area: area) { [self] payload in
                switch payload["action"] {
                case .string("catalog"):
                    return .object(["revision": .number(Double(revision)), "bindings": .array([binding]),
                                    "installations": .array([])])
                case .string("bind"):
                    guard let proposal = payload["binding"], proposal["id"] == binding["id"],
                          payload["revision"]?.intValue == revision, proposal["version"] == binding["version"] else {
                        throw ServerError.response(status: 409, message: "Reload before saving.")
                    }
                    writes += 1
                    revision += 1
                    binding = proposal.updating("version", .number(Double(revision)))
                    return .object(["revision": .number(Double(revision))])
                default: throw ServerError.invalidResponse
                }
            }
        }
    }

    @Test func twoClientsReconcileAConflictingEditThenRevoke() async throws {
        let host = Host()
        let first = host.client(), second = host.client()
        await first.refresh()
        await second.refresh()
        let grant = try #require(Selection(connector: host.connector, draft: BindingDraft(existing: host.binding).value))
        let choice = grant.setting(.localModel, enabled: true)
        let activation = try ComponentActivationSource.selection(choice, in: .object([:]))
        #expect(activation["sources"]?["example"]?["dataPurposes"] == nil)
        try await first.change("bind", ["binding": choice], at: 1)
        #expect(first.bindings.first?.strings("dataPurposes") == ["display", "localModel"])
        do {
            try await second.change("bind", ["binding": grant.setting(.index, enabled: true)], at: 1)
            Issue.record("A stale editor must refresh before changing permissions.")
        } catch ServerError.response(409, _) {}
        #expect(host.writes == 1)
        #expect(second.bindings == first.bindings)
        let latest = try #require(second.bindings.first)
        let updated = try #require(Selection(connector: host.connector, draft: BindingDraft(existing: latest).value))
        try await second.change("bind", ["binding": updated.revokingAll()], at: 2)
        await first.refresh(force: true)
        #expect(first.bindings == second.bindings)
        #expect(first.bindings.first?["dataPurposes"] == .array([]))
        #expect(host.writes == 2)
    }

    #if DEBUG
    @Test func allPurposeLabelsFollowInterfaceLanguage() throws {
        let suite = "aides.purposes." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(language) {
            language.language = .english
            let english = Selection.Use.allCases.map(\.label)
            language.language = .simplifiedChinese
            let chinese = Selection.Use.allCases.map(\.label)
            #expect(Set(english).count == 7)
            #expect(Set(chinese).count == 7)
            #expect(Set(english).isDisjoint(with: chinese))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PURPOSE_EVIDENCE"] != nil))
    func captureSyntheticEditor() async throws {
        let location = try #require(ProcessInfo.processInfo.environment["AIDES_PURPOSE_EVIDENCE"])
        let folder = URL(fileURLWithPath: location)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "aides.purposes." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        let host = Host()
        let before = host.binding
        try await DesktopLocalization.$shared.withValue(language) {
            for dark in [false, true] {
                for chinese in [false, true] {
                    language.language = chinese ? .simplifiedChinese : .english
                    let type = DesktopTypography(ui: chinese ? 18 : 14)
                    let size = NSSize(width: chinese ? 420 : 610, height: 960)
                    let panel = Form {
                        ComponentDataPurposeSection(connector: host.connector, draft: .constant(before),
                                                    selectingSource: false)
                    }
                    .formStyle(.grouped)
                    .frame(width: size.width, height: size.height)
                    .environment(\.desktopTypography, type)
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .font(type.uiFont(.body))
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                          styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let view = NSHostingView(rootView: panel)
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(200))
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let data = try #require(image.representation(using: .png, properties: [:]))
                    let name = (chinese ? "zh" : "en") + (dark ? "-dark.png" : "-light.png")
                    try data.write(to: folder.appending(path: name))
                }
            }
        }
        #expect(host.writes == 0)
        #expect(host.binding == before)
    }
    #endif
}

#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Only the test process's hidden hosting view is inspected. No service,
/// model, global input, or real connection participates in this test.
@MainActor @Suite(.serialized)
struct ReplyReselectionWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_REPLY_RESELECTION_WINDOWS"] != nil))
    func waitingReplyActions() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_REPLY_RESELECTION_WINDOWS"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        for language in [AppLanguage.simplifiedChinese, .english] {
            var domain = prior
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let name = "synthetic.reselection." + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: name))
            defer { preferences.removePersistentDomain(forName: name) }
            let localization = DesktopLocalization(preferences: preferences)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                try await exercise(in: directory, preferences: preferences, zh: language == .simplifiedChinese)
            }
        }
    }

    private func exercise(in directory: URL, preferences: UserDefaults, zh: Bool) async throws {
        let workspace = Workspace()
        let current = ModelProfile(name: "Example MLX", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        let legacy = ModelProfile(name: "Previous", kind: .ollama, endpoint: "", model: "legacy")
        workspace.state.models = [current, legacy]
        try #require(workspace.replyOrigins == nil)
        let cases: [(String, ModelProfile, Bool?)] = [
            ("required", current, true), ("required-legacy", legacy, true),
            ("false", current, false), ("omitted", current, nil), ("omitted-legacy", legacy, nil)
        ]
        for (label, model, hint) in cases {
            var task = RunSummary(title: "Waiting", chatID: UUID(), modelID: model.id, inputMessageID: UUID())
            task.status = .waiting
            task.reselectForNewMessage = hint
            // A display string alone must not decide which actions appear.
            if hint != nil { task.error = RunSummary.reselectModelAndSources }
            let summary = try AppJSON.decoder().decode(RunSummary.self, from: AppJSON.encoder().encode(task))
            try #require(summary.reselectForNewMessage == hint)
            workspace.state.tasks = [summary]
            let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound)
            let scheme: ColorScheme = zh ? .light : .dark
            var reviews = 0
            let view = ReplyRecovery(workspace: workspace, task: summary, event: nil,
                                     archived: false, canReview: true, review: { reviews += 1 })
                .padding(14).frame(width: 318, height: 270, alignment: .topLeading)
                .background(DesktopSurface.chat(in: scheme)).desktopColors()
                .defaultAppStorage(preferences)
                .environment(\.desktopTypography, type)
                .environment(\.colorScheme, scheme)
                .environment(\.locale, L10n.locale)
                .font(type.uiFont(.body))
            let host = NSHostingView(rootView: view)
            let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 318, height: 270),
                                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.ignoresMouseEvents = true
            panel.alphaValue = 0
            panel.appearance = NSAppearance(named: zh ? .aqua : .darkAqua)
            panel.contentView = host
            panel.orderBack(nil)
            defer { panel.close() }

            @MainActor func controls() -> [String: AnyObject] {
                var windows: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
                _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 24, y: 24)))
                var found = [String: AnyObject]()
                var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>()
                while let item = pending.popLast(), seen.count < 1000 {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    if let id = item.accessibilityIdentifier?(), id.hasPrefix("reply-") { found[id] = item }
                    pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                return found
            }

            let required = hint == true
            let needsModel = model.needsMLXReplacement
            let expected = required ? "reply-new-message-required" : needsModel ? "reply-rebind" : "reply-retry"
            for _ in 0..<35 {
                try await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
                let items = controls()
                if items[expected] != nil && items["reply-sources"] != nil { break }
            }
            let items = controls()
            try #require(Set(items.keys) == Set([expected, "reply-sources"]), "Unexpected controls in \(label)")
            let review = try #require(items["reply-sources"])
            try #require(review.isAccessibilityEnabled?() == true)
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let data = try #require(pixels.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: (zh ? "zh-light-" : "en-dark-") + label + ".png"),
                           options: .atomic)
            try #require(reviews == 0)
            try #require(review.accessibilityPerformPress?() == true)
            try await Task.sleep(for: .milliseconds(100))
            #expect(reviews == 1)
            #expect(workspace.state.tasks.first?.status == .waiting && workspace.state.tasks.first?.modelID == model.id)
        }
    }
}
#endif

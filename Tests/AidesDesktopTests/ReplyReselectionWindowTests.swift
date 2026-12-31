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
        let cases: [(String, ModelProfile, Bool?, WorkStatus, ProgressReason?, String)] = [
            ("required", current, true, .waiting, nil, "reply-new-message-required"),
            ("required-legacy", legacy, true, .waiting, nil, "reply-new-message-required"),
            ("false", current, false, .waiting, nil, "reply-retry"),
            ("verified-host-receipt", current, false, .waiting, nil, "reply-retry"),
            ("later-request-host-receipt", current, false, .waiting, .deliveryUnknown, "reply-retry"),
            ("unconfirmed-host-receipt", current, nil, .waiting, nil, "reply-recorded-result"),
            ("omitted", current, nil, .waiting, nil, "reply-retry"),
            ("omitted-legacy", legacy, nil, .waiting, nil, "reply-rebind"),
            ("permission", current, nil, .waiting, .approvalChanged, "reply-review-required"),
            ("checkpoint", legacy, nil, .waiting, .invalidCheckpoint, "reply-review-required"),
            ("expired", current, nil, .failed, nil, "reply-selection-expired"),
            ("gap", current, nil, .completed, nil, "reply-evidence-missing")
        ]
        for (label, model, hint, status, reason, expected) in cases {
            let chat = UUID(), origin = UUID()
            var task = RunSummary(title: "Reply", chatID: chat, modelID: model.id, inputMessageID: origin)
            task.status = status
            task.reselectForNewMessage = hint
            if label.hasSuffix("-host-receipt") {
                task.hostRecovery = .receiptSaved
                task.hostExitCode = 0
            }
            // A display string alone must not decide which actions appear.
            if hint != nil { task.error = RunSummary.reselectModelAndSources }
            if status == .failed { task.error = RunSummary.reselectForNewMessage }
            let summary = try AppJSON.decoder().decode(RunSummary.self, from: AppJSON.encoder().encode(task))
            try #require(summary.reselectForNewMessage == hint)
            workspace.state.tasks = [summary]
            let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound)
            let scheme: ColorScheme = zh ? .light : .dark
            let event = reason != nil || status == .completed ? TaskProgress(
                workspaceID: UUID(), taskID: task.id, chatID: chat, originMessageID: origin, sequence: 2,
                status: status, phase: status == .completed ? .completed : .waiting,
                verified: 1, missing: status == .completed ? 1 : 0, reason: reason, date: .now
            ) : nil
            let view = ReplyRecovery(workspace: workspace, task: summary, event: event, archived: false)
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

            for _ in 0..<35 {
                try await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
                if controls()[expected] != nil { break }
            }
            let items = controls()
            // An old receipt must never offer the next-message source picker.
            try #require(Set(items.keys) == Set([expected]), "Unexpected controls in \(label)")
            if expected == "reply-retry" {
                let retry = try #require(items[expected])
                #expect(retry.isAccessibilityEnabled?() == true)
            }
            let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let data = try #require(pixels.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: (zh ? "zh-light-" : "en-dark-") + label + ".png"),
                           options: .atomic)
            #expect(workspace.turnSelections[chat] == nil)
            #expect(workspace.state.tasks.first?.status == status && workspace.state.tasks.first?.modelID == model.id)
        }
    }
}
#endif

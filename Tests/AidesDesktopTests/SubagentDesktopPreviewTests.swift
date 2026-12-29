#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Opt-in PNGs of the actual controls. No workspace, client, subscription or
/// model is needed. Use AppKit to include the native switch in the capture.
@MainActor
struct SubagentDesktopPreviewTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SUBAGENT_PREVIEWS"]?.isEmpty == false))
    func narrowConsentAndExpandedProgress() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_SUBAGENT_PREVIEWS"])
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let suite = "subagent-desktop-preview-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        try await DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.simplifiedChinese, .english] {
                localization.language = language
                for scheme in [ColorScheme.light, .dark] {
                    let prefix = (language == .english ? "en" : "zh") + (scheme == .light ? "-light-" : "-dark-")
                    let type = DesktopTypography(ui: DesktopTypography.uiRange.upperBound)
                    let frames = try snapshots()
                    for (name, frame) in frames {
                        let root = frame
                            .font(type.uiFont(.body))
                            .frame(width: 208, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(14)
                            .background(DesktopSurface.chat(in: scheme))
                            .desktopColors()
                            .defaultAppStorage(preferences)
                            .environment(\.desktopTypography, type)
                            .environment(\.locale, L10n.locale)
                            .environment(\.colorScheme, scheme)
                        try await capture(root, scheme: scheme, to: folder.appending(path: prefix + name + ".png"))
                    }
                }
            }
        }
    }

    private func snapshots() throws -> [(String, AnyView)] {
        var selection = TurnSelection(revision: 1)
        selection.lookup = true
        selection.subagents = true
        selection.documents = [UUID(), UUID()]
        selection.approved = selection.documents
        let consent = ChatSubagentConsent(selection: .constant(selection), compatible: true)
            .toggleStyle(.switch)

        let now = Date()
        var one = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .document, sourceOrdinal: 2)
        var two = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .document, sourceOrdinal: 1)
        var three = SubagentProgress(id: UUID(), ordinal: 3, local: false, source: .tasks)
        one.start(at: now.addingTimeInterval(-12))
        two.start(at: now.addingTimeInterval(-12))
        two.finish(.completed, at: now.addingTimeInterval(-7))
        two.followUp()
        two.start(at: now.addingTimeInterval(-3))
        three.start(at: now.addingTimeInterval(-12))
        three.continueReading()
        three.start(at: now.addingTimeInterval(-6))
        let live = [one, two, three]
        try #require(SubagentProgress.valid(live, status: .running))
        let active = progress(live, replying: true)
        let stopping = progress(live, replying: true, pending: [two.id])
        one.finish(.completed, at: now)
        two.finish(.cancelled, at: now, sentToCloud: true)
        three.finish(.failed, at: now, failure: .unverified)
        let finished = [one, two, three]
        let generating = progress(finished, replying: true)
        let saved = try archive(finished, at: now)
        #expect(saved == finished)
        #expect(ChatSubagentProgress.summary(saved) != ChatSubagentProgress.summary(saved, replyRunning: true))
        return [("consent", AnyView(consent)), ("active", active), ("stopping", stopping),
                ("generating", generating), ("history", progress(saved, replying: false))]
    }

    /// The enclosing transcript normally supplies the disclosure label and
    /// the cancel handler. History has no interactive cancellation path.
    private func progress(_ agents: [SubagentProgress], replying: Bool, pending: Set<UUID> = []) -> AnyView {
        let cancel: ((SubagentProgress) -> Void)? = replying ? { _ in } : nil
        return AnyView(VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: ChatSubagentProgress.summary(agents, replyRunning: replying))
                .fixedSize(horizontal: false, vertical: true)
            ChatSubagentProgress(agents: agents, stopping: pending, cancel: cancel)
        }
        .desktopUIFont(.callout)
        .foregroundStyle(DesktopSecondary()))
    }

    private func archive(_ agents: [SubagentProgress], at now: Date) throws -> [SubagentProgress] {
        let origin = UUID(), chat = UUID()
        var task = RunSummary(title: "Reply", chatID: chat, now: now, id: UUID(), inputMessageID: origin)
        task.status = .completed
        var event = TaskProgress(workspaceID: UUID(), taskID: task.id, chatID: chat, originMessageID: origin,
                                 attemptID: UUID(), sequence: 8, status: .completed, phase: .completed,
                                 verified: 1, missing: 2, date: now)
        event.subagents = agents
        var history = ReplyHistory()
        try history.append(.init(summary: event, events: [], reset: true, hasMore: false), for: task, origin: origin)
        return try #require(history.events.last?.validatedSubagents(for: task))
    }

    private func capture(_ root: some View, scheme: ColorScheme, to file: URL) async throws {
        let host = NSHostingView(rootView: root)
        let panel = NSPanel(contentRect: .init(origin: .zero, size: host.fittingSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        panel.contentView = host
        panel.orderBack(nil)
        try await Task.sleep(for: .milliseconds(80))
        panel.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        try #require(host.bounds.width == 236 && host.bounds.height > 130)
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: file, options: .atomic)
    }
}
#endif

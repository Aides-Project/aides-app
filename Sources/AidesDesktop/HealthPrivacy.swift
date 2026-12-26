import AidesCore
import AppKit
import SwiftUI

extension View {
    /// The report and the optional one-time tile share the same privacy
    /// boundary. The owner also cancels its request and rejects late replies.
    func healthPrivacy(workspace: Workspace, client: ComponentClient, binding: ComponentJSON,
                       expires: Date?, clear: @escaping @MainActor () -> Void) -> some View {
        modifier(HealthPrivacyModifier(workspace: workspace, client: client,
                                       binding: binding, expires: expires, clear: clear))
    }
}

struct HealthDisplayDeadline: Equatable {
    let expiry: Date?

    init(_ report: Date?, binding: ComponentJSON, connector: ComponentJSON?, accountExpiry: Int?) {
        // Start no timer until the view has a request or result to discard.
        guard let report else { expiry = nil; return }
        let grants = [binding["expires"]?.intValue, connector?["expires"]?.intValue, accountExpiry]
        expiry = grants.compactMap { $0 }.reduce(report) { min($0, Date(timeIntervalSince1970: Double($1))) }
    }

    func remaining(at now: Date) -> TimeInterval? {
        expiry.map { max(0, $0.timeIntervalSince(now)) }
    }
}

private struct HealthPrivacyModifier: ViewModifier {
    @Environment(\.appearsActive) private var active
    @Environment(\.scenePhase) private var phase
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let expires: Date?
    let clear: @MainActor () -> Void

    private var connector: ComponentJSON? {
        client.bindings.first { $0.fieldID == binding.text("connector") && $0.text("kind") == "connector" }
    }

    private var available: Bool {
        active && phase == .active && ChatSession(workspace) != nil && client.areaEnabled &&
            binding.flag("enabled") && client.bindings.contains(binding) &&
            !client.pagePresentation(binding).needsReview
    }

    func body(content: Content) -> some View {
        let deadline = HealthDisplayDeadline(expires, binding: binding, connector: connector,
                                             accountExpiry: connector.flatMap { client.accountExpiry(for: $0) })
        let hidden = expires != nil && (!available || deadline.remaining(at: .now) == 0)
        content
            .privacySensitive()
            .textSelection(.disabled)
            .environment(\.selectionContext, nil)
            .environment(\.selectionSource, nil)
            .environment(\.recordOffer, nil)
            .environment(\.componentReference, nil)
            .environment(\.plotExportLease, nil)
            .environment(\.openURL, OpenURLAction { _ in .discarded })
            .opacity(hidden ? 0 : 1)
            .accessibilityHidden(hidden)
            .allowsHitTesting(!hidden)
            .onChange(of: available, initial: true) { if !available { clear() } }
            .onChange(of: binding) { clear() }
            .onChange(of: connector) { clear() }
            .onChange(of: client.epoch) { clear() }
            .onChange(of: client.chatProject) { clear() }
            .onChange(of: ChatSession(workspace)) { clear() }
            .onChange(of: workspace.files.board.host) { clear() }
            .onChange(of: workspace.currentWorkspaceID) { clear() }
            .onDisappear(perform: clear)
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clear() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in clear() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in clear() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in clear() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in clear() }
            .task(id: deadline) {
                guard let delay = deadline.remaining(at: .now) else { return }
                guard available else { clear(); return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                if !Task.isCancelled { clear() }
            }
    }
}

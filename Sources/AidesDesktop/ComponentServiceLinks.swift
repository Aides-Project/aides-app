import AidesCore
import AppKit
import SwiftUI

/// Held by the native page for the lifetime of this approved result. A
/// component cannot supply a callback or invoke the system browser.
@MainActor
struct ComponentServiceLinks {
    let approval: String
    let links: ServiceLinks
    let active: () -> Bool
    let authorize: (ComponentJSON) async throws -> ComponentJSON

    init?(workspace: Workspace, client: ComponentClient, binding: ComponentJSON,
          action: ComponentJSON, result: ComponentJSON, approval: ComponentJSON?) {
        guard !workspace.isPreview, let session = ChatSession(workspace),
              let key = approval?.stringValue, UUID(uuidString: key) != nil,
              let op = client.nativeHostOperation(action, page: binding),
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let links = ServiceLinks(operation: op, result: result, resources: connector.strings("resources")),
              action.fieldID == action.text("operation") || (links.source == .group && !ServiceLinks.privateOutput(op))
        else { return nil }
        self.links = links
        self.approval = key
        let epoch = client.epoch, project = client.chatProject
        active = {
            session == ChatSession(workspace) && project == client.chatProject && client.epoch == epoch &&
                client.nativeHostOperation(action, page: binding) == op
        }
        authorize = { claim in
            try await client.pageRequest("page", binding: binding, fields: ["serviceLink": claim])
        }
    }

    static func pageOutput(_ result: ComponentJSON) -> ComponentJSON {
        var visible = GroupServiceLinks.removingTargets(result)
        if let items = visible["items"]?.arrayValue {
            visible = visible.updating("items", .array(items.map(GroupServiceLinks.removingTargets)))
        }
        return visible
    }

    func destination(column: String, item: ComponentJSON, index: Int) -> ComponentDestination? {
        switch links.source {
        case .zoom, .canva, .googleOffice, .googleCalendar, .outlookCalendar, .toggl:
            guard column == "link", links.destinations.indices.contains(index) else { return nil }
            return links.destinations[index]
        case .sec:
            guard column == "url", let url = ComparisonReport.filing(item) else { return nil }
            return destination(url.absoluteString)
        case .books:
            guard column == "link", let link = item["link"]?.stringValue else { return nil }
            return destination(link)
        case .group: return links.group?.destination(column: column, item: item, index: index)
        case .worldBank: return nil
        }
    }

    func destination(_ text: String) -> ComponentDestination? {
        links.destinations.first { $0.url.absoluteString == text }
    }
}

/// The only side effect is injected by the native confirmation button. Keep
/// the preflight and final checks on the same actor as the window and session.
@MainActor
enum ServiceLinkHandoff {
    static func confirm(_ target: ComponentDestination, approved: ServiceLinks, approval: String,
                        active: () -> Bool, authorize: (ComponentJSON) async throws -> ComponentJSON,
                        open: (URL) -> Bool) async throws -> Bool {
        try Task.checkCancellation()
        guard active(), approved.destinations.contains(target) else { return false }
        let claim = ComponentJSON.object(["approval": .string(approval), "digest": .string(target.serviceLinkDigest)])
        let start = ContinuousClock.now
        let reply = try await authorize(claim)
        try Task.checkCancellation()
        guard reply["serviceLink"] == claim, let ttl = reply["milliseconds"]?.intValue, (1...5000).contains(ttl),
              active(), start.duration(to: .now) < .milliseconds(ttl) else { return false }
        return open(target.url)
    }
}

struct ServiceLinkButton: View {
    let context: ComponentServiceLinks
    let target: ComponentDestination
    @ViewState private var reviewing = false
    @ViewState private var opening: Task<Void, Never>?
    @ViewState private var opened = false
    @ViewState private var failed = false

    private var label: String {
        switch context.links.source {
        case .googleCalendar: L10n.text("Open event in Google Calendar…")
        case .outlookCalendar: L10n.text("Open event in Outlook…")
        case .toggl: L10n.text("Go to my Toggl timer…")
        case .zoom: L10n.text("Open Zoom meeting…")
        case .canva: L10n.text("Open in Canva…")
        case .googleOffice: L10n.text("Open selected Google file…")
        case .group:
            context.links.group?.resource == nil ? target.url.absoluteString : L10n.text("Open original…") + " " + target.domain
        case .sec, .worldBank, .books: target.url.absoluteString
        }
    }

    private var notice: String {
        switch context.links.source {
        case .group where context.links.group?.resource != nil:
            L10n.text("Check the destination and your browser account. Your browser may use a different account from Aides.")
        case .toggl:
            L10n.text("This opens the timer for the account signed in to Toggl in your browser. Check that account before making changes.")
        case .googleCalendar, .outlookCalendar:
            L10n.text("Check the account signed in to your browser before viewing this calendar event.")
        default: L10n.text("The site may track your visit.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { reviewing = true } label: {
                Label(label, systemImage: opened ? "checkmark.circle" : "arrow.up.right.square")
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.link)
            .disabled(opened || opening != nil || !context.active())
            .accessibilityIdentifier("component-service-link")
            if failed {
                Text(L10n.text("Could not open this link. Check access and request a fresh result."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        }
        .privacySensitive()
        .alert(L10n.text("Open this link in your browser?"), isPresented: $reviewing) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Open in Browser"), action: confirm)
        } message: {
            Text(verbatim: target.url.absoluteString + "\n" + notice)
        }
        .onDisappear { reviewing = false; opening?.cancel() }
    }

    private func confirm() {
        guard !opened, opening == nil else { return }
        failed = false
        opening = Task {
            defer { opening = nil }
            do {
                opened = try await ServiceLinkHandoff.confirm(target, approved: context.links,
                    approval: context.approval, active: context.active, authorize: context.authorize,
                    open: { NSWorkspace.shared.open($0) })
                failed = !opened
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

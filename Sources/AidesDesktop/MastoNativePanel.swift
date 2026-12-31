import AidesCore
import SwiftUI

struct MastoNativeWords {
    let language: AppLanguage

    @MainActor
    static func display(for client: ComponentClient) -> Self {
        Self(language: .match(client.componentPreferences ?? ComponentCopy.preferred))
    }

    func number(_ value: Int) -> String {
        value.formatted(.number.grouping(.never).locale(language.resolved.locale))
    }

    func retry(after seconds: Int) -> String {
        L10n.plural("component.masto.panel.retry", count: seconds, language: language)
    }

    func audience(_ key: String) -> String {
        switch key {
        case "public": L10n.text("Public (including public feeds)", id: "component.masto.audience.public", language: language)
        case "unlisted": L10n.text("Unlisted (public on profile and by link)",
            id: "component.masto.audience.unlisted", language: language)
        case "private": L10n.text("Followers and mentioned accounts", id: "component.masto.audience.private", language: language)
        case "direct": L10n.text("Mentioned accounts only (no end-to-end encryption)",
            id: "component.masto.audience.direct", language: language)
        default: L10n.text("Choose an audience", id: "component.masto.audience.prompt", language: language)
        }
    }

    func notice(_ key: String) -> String {
        switch key {
        case "denied": L10n.text("Request declined. Preview again before publishing.",
            id: "component.masto.notice.denied", language: language)
        case "expired": L10n.text("Preview expired. Preview again before publishing.",
            id: "component.masto.notice.expired", language: language)
        case "invalid": L10n.text("Check the instance limit, language and mentions, then preview again.",
            id: "component.masto.notice.invalid", language: language)
        case "offline": L10n.text("Instance unreachable. Check your connection.",
            id: "component.masto.notice.offline", language: language)
        case "removed": L10n.text("This post was removed or is no longer visible.",
            id: "component.masto.notice.removed", language: language)
        case "rateLimited": L10n.text("Too many requests. Wait before trying again.",
            id: "component.masto.notice.rateLimited", language: language)
        case "empty": L10n.text("No matches on this page.", id: "component.masto.notice.empty", language: language)
        case "partial": L10n.text("Partial results. The timeline may be incomplete.",
            id: "component.masto.notice.partial", language: language)
        case "bookmark": L10n.text("Bookmark verified.", id: "component.masto.notice.bookmarked", language: language)
        case "unbookmark": L10n.text("Removal verified.", id: "component.masto.notice.removal", language: language)
        case "cleanup": L10n.text("Published. Check the saved draft on this device before using it again.",
            id: "component.masto.notice.cleanup", language: language)
        case "check": L10n.text("Activity shows completion, but the receipt is missing. Check your profile or bookmarks before trying again.",
            id: "component.masto.notice.noReceipt", language: language)
        case "unknown": L10n.text("Result unknown. Do not resend. Check Activity and your profile or bookmarks on the original instance.",
            id: "component.masto.notice.unknown", language: language)
        default: L10n.text("Reload the post and check this account’s access before continuing.",
            id: "component.masto.notice.reload", language: language)
        }
    }
}

/// The only renderer for the Mastodon View. Never interpret package-supplied
/// buttons or invoke a data source when opening or refreshing this page.
struct MastoNativePanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    @ViewState private var session: MastoNativeSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()

    private var words: MastoNativeWords {
        .display(for: client)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(verbatim:title).desktopUIFont(.title2,weight:.semibold)
                Spacer()
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            if ChatSession(workspace) == nil {
                Text(L10n.text("Offline", language: words.language))
            } else if let session, session.current {
                content(session).id(ObjectIdentifier(session))
                    .task {
                        try? await Task.sleep(for:.seconds(max(0,session.deadline.timeIntervalSinceNow)))
                        if !Task.isCancelled { session.close() }
                    }
            } else if failed || session != nil {
                if let session, session.deadline <= .now {
                    Text(L10n.text("This session expired. Reload to check access again.",
                        id: "component.masto.panel.expired", language: words.language))
                } else {
                    Text(L10n.text("Couldn’t verify access. Reload or check this Mastodon account in Area Settings.",
                        id: "component.masto.panel.unverified", language: words.language))
                }
                Button(L10n.text("Reload", language: words.language)) { reload = UUID() }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .privacySensitive()
        .buttonStyle(.desktopFlat)
        .task(id: ChatSession(workspace)) { await load() }
        .id(reload)
        .onChange(of:session?.current) { if $1 == false { session?.close() } }
        .onDisappear { session?.close(); session = nil }
    }

    private func load() async {
        session?.close()
        session = nil
        failed = false
        guard !workspace.isPreview, let context = ChatSession(workspace), context.device != nil,
              workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID") else { failed = true; return }
        let epoch = client.epoch
        do {
            let response = try await client.pageRequest("page",binding:binding)
            let item = client.installations.first { $0["id"] == binding["installation"] }
            let page = try ComponentPage(response["page"] ?? .null,tables:item?["locales"]?.objectValue ?? [:],
                                         preferences:client.componentPreferences)
            try Task.checkCancellation()
            guard client.epoch == epoch, context == ChatSession(workspace) else { failed = true; return }
            session = MastoNativeSession(client:client,binding:binding,page:page,
                connected:{ [workspace,client] in
                    context == ChatSession(workspace) &&
                        workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID")
                },
                linksFor:{ [workspace,client,binding] action,data,key in
                    let fields = page.resultNode(for:action.fieldID)?.strings("fields") ?? []
                    guard fields.contains("link") else { return nil }
                    return ComponentServiceLinks(workspace:workspace,client:client,binding:binding,
                                                 action:action,result:data,approval:key)
                },bookmarksChanged:{ [client,binding] status in
                    client.recordMastoBookmarks(view:binding,status:status)
                },posted:{ [client,binding] sent in
                    do {
                        try MastoDrafts.shared.discard(ifMatching:sent,client:client,binding:binding)
                        return true
                    } catch { return false }
                })
            failed = session == nil
        } catch { if !Task.isCancelled { failed = true } }
    }

    private func content(_ session: MastoNativeSession) -> some View {
        VStack(alignment:.leading,spacing:12) {
            if let grant = client.bindings.first(where: { $0["id"] == binding["connector"] }),
               let identity = client.connections.first(where: { $0["id"] == grant["connection"] }) {
                Text(verbatim: client.accountLabel(identity)).desktopUIFont(.headline)
            }
            Text(verbatim:session.access.account).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if session.busy { ProgressView().controlSize(.small) }
            if session.unknown {
                Text(words.notice("unknown")).foregroundStyle(DesktopWarning())
                Button(L10n.text("I checked the original instance",
                    id: "component.masto.panel.checkedInstance", language: words.language),action:session.checkedOriginal)
            }
            if let key = session.notice, key != "unknown" {
                Text(words.notice(key))
                if let seconds = session.result?["retryAfter"]?.intValue {
                    Text(words.retry(after: seconds))
                }
            }
            if session.operation == "post", let receipt = session.rows.first {
                VStack(alignment:.leading,spacing:6) {
                    Label(L10n.text("Published", id: "component.masto.panel.published", language: words.language),
                          systemImage: "checkmark.circle")
                        .desktopUIFont(.headline)
                    Text(verbatim: receipt.text("title"))
                    DisclosureGroup(L10n.text("Post link and ID",
                        id: "component.masto.panel.linkAndID", language: words.language)) {
                        ServiceFacts([receipt.text("link"), "#" + receipt.fieldID]).textSelection(.enabled)
                    }
                    Text(words.audience(receipt.text("visibility")))
                    switch receipt.text("readback") {
                    case "verified": Text(L10n.text("Verified by reading back the post.",
                        id: "component.masto.panel.readback.verified", language: words.language))
                    case "notAuthorized": Text(L10n.text("No read permission. Check the post on your profile.",
                        id: "component.masto.panel.readback.noAccess", language: words.language))
                    default: Text(L10n.text("Readback unavailable. Check the original before posting again.",
                        id: "component.masto.panel.readback.unavailable", language: words.language))
                    }
                }
                .fixedSize(horizontal:false,vertical:true)
            }
            if session.access.allowed.contains("preview") {
                MastoNativeComposer(session:session,words:words)
            }
            MastoNativeTimeline(session:session,words:words)
        }
        .disabled(session.locked)
        // Keep the timer alive when the composer is collapsed.
        .task(id:session.preview?.expiry) {
            guard let expiry = session.preview?.expiry else { return }
            try? await Task.sleep(for:.seconds(max(0,expiry.timeIntervalSinceNow)))
            if !Task.isCancelled { session.expirePreview() }
        }
        .sheet(isPresented:Binding(get:{ session.pending != nil },set:{ presented in
            if !presented, let pending = session.pending { session.decide(pending,allow:false) }
        })) {
            if let request = session.pending {
                ComponentApprovalSheet(source:client.pagePresentation(binding).label,summary:request.text("summary"),
                    detail:request["review"],devices:request["executionDevice"] == nil ? DecisionDevices.localReview(in:workspace) :
                        DecisionDevices(request).labels(in:workspace,reviewing:true)) { choice in
                            session.decide(request,allow:choice == true)
                        }
                    .interactiveDismissDisabled()
                    .task { await session.pickup(request) }
            }
        }
    }
}

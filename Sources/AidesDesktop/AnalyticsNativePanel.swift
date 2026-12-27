import AidesCore
import SwiftUI

struct AnalyticsNativePanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    @Environment(\.analyticsTileFocus) private var focus
    @ViewState private var session: AnalyticsNativeSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()
    @ViewState private var reviewing: AnalyticsResourceReview?
    @ViewState private var reviewUnavailable = false

    static func applies(_ binding: ComponentJSON, client: ComponentClient) -> Bool {
        guard binding.text("kind") == "view" else { return false }
        return client.installations.contains {
            $0["id"] == binding["installation"] && $0["manifest"]?.fieldID == "website-analytics"
        } || client.bindings.contains {
            $0["id"] == binding["connector"] && AnalyticsNativeSource(rawValue:$0.text("entry")) != nil
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:title).desktopUIFont(.title2,weight:.semibold).accessibilityAddTraits(.isHeader)
            if ChatSession(workspace) == nil {
                Text(L10n.text("Offline"))
            } else if let session, session.current {
                AnalyticsNativeControls(session:session) { id in
                    reviewing = AnalyticsResourceReview(session,client:client,id:id)
                    reviewUnavailable = reviewing == nil
                }
                .disabled(session.locked)
                .sheet(item:$reviewing) { review in
                    let editor = review.editor
                    if session.current, editor.isVisible(in:client), editor.revision == client.revision {
                        ComponentBindingEditor(workspace:workspace,client:client,revision:editor.revision,
                                               item:editor.item,entry:editor.entry,draft:review.draft)
                            .managementSheetSize()
                    } else {
                        Text(L10n.text("Permission denied.")).modalBackdropDismiss()
                    }
                }
                .sheet(isPresented:Binding(get:{ session.pending != nil },set:{ open in
                    if !open, let review = session.pending { session.decide(review,allow:false) }
                })) {
                    if let review = session.pending {
                        ComponentApprovalSheet(source:client.pagePresentation(binding).label,
                            summary:review.text("summary"),detail:review["review"],
                            devices:review["executionDevice"] == nil ? DecisionDevices.localReview(in:workspace) :
                                DecisionDevices(review).labels(in:workspace,reviewing:true)) { choice in
                                session.decide(review,allow:choice == true)
                            }
                            .interactiveDismissDisabled()
                            .task { await session.pickup(review) }
                    }
                }
                .task(id:ObjectIdentifier(session)) {
                    try? await Task.sleep(for:.seconds(max(0,session.deadline.timeIntervalSinceNow)))
                    if !Task.isCancelled { session.close() }
                }
                if reviewUnavailable {
                    Text(ccText("Could not open access review. Reload the sources and try again.",
                                "无法打开访问复核，请重新载入来源后重试。"))
                        .foregroundStyle(DesktopWarning())
                    Button(L10n.text("Reload")) { reload = UUID() }.disabled(session.locked)
                }
            } else if session != nil || failed {
                Text(ccText("Check the connection and display permissions in Manage sources, then reload.",
                            "请在管理来源中检查连接和展示权限，然后重新载入。"))
                Button(L10n.text("Reload")) { reload = UUID() }
            } else { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .id(reload)
        .task(id:ChatSession(workspace)) { await loadPage() }
        .onChange(of:client.epoch) { reload = UUID() }
        .onChange(of:session?.current) { if $1 == false { session?.close(); reviewing = nil } }
        .onDisappear { session?.close(); session = nil; reviewing = nil }
    }

    // Fetch only the validated presentation. The report dataSource belongs
    // to explicit paired comparisons and never goes through PageReadBatch.
    private func loadPage() async {
        session?.close()
        session = nil
        failed = false
        reviewUnavailable = false
        guard let context = ChatSession(workspace), !workspace.isPreview,
              let id = workspace.currentWorkspaceID, client.catalog?["workspaceID"] == .string(id.uuidString),
              let item = client.installations.first(where:{ $0["id"] == binding["installation"] })
        else { failed = true; return }
        let epoch = client.epoch
        do {
            let response = try await client.pageRequest("page",binding:binding)
            let page = try ComponentPage(response["page"] ?? .null,tables:item["locales"]?.objectValue ?? [:],
                                         preferences:client.componentPreferences)
            guard !Task.isCancelled, epoch == client.epoch, context == ChatSession(workspace) else { return }
            let location = focus?.take(view:binding,client:client,device:workspace.deviceID,
                                       connection:workspace.connectionRevision,online:true)
            session = AnalyticsNativeSession(client:client,binding:binding,page:page,location:location) {
                [workspace] in context == ChatSession(workspace) && id == workspace.currentWorkspaceID
            }
            failed = session == nil
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}

struct AnalyticsNativeControls: View {
    let session: AnalyticsNativeSession
    let review: (String) -> Void
    private var access: AnalyticsNativeAccess { session.access }
    private var page: ComponentPage { session.page }
    private var ga: Bool { access.source == .ga4 }
    private var report: Bool { access.allowed.contains("report") }
    private var details: Bool { access.allowed.contains("details") }
    private var chinese: Bool { page.copy.languages.first == "zh-Hans" }
    private func text(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private func selection(_ key: String) -> Binding<String> {
        Binding(get:{ session.fields.text(key) },set:{ session.set(key,to:$0) })
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Label { Text(verbatim:access.accountLabel) } icon: { Image(systemName:"person.crop.circle") }
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).help(access.accountID)
                .accessibilityHint(access.accountID)
            if access.allowed.contains(access.source.directory) { button(access.source.directory) }
            if access.resources.isEmpty || (!report && !details) {
                Text(page.localize("@l10n:page."+access.source.rawValue+".intro"))
                Text(text("Allow the report or details and display access for the selected resource.",
                          "请为选中的资源允许读取报表或明细，并授予展示权限。")).foregroundStyle(DesktopSecondary())
            } else {
                DesktopPicker(ga ? text("GA4 property","GA4 属性") : text("Site","站点"),
                              selection: selection("resource"), options: [
                    DesktopOption("", text("Choose…","请选择…"))
                ] + access.resources.map { DesktopOption($0, $0) })
                .help(session.fields.text("resource"))
                if access.resources.contains(session.fields.text("resource")) {
                    if session.fields.text("resource").count > 30 {
                        Text(verbatim:session.fields.text("resource")).desktopUIFont(.caption)
                    }
                    filters
                }
            }
            if session.busy { ProgressView().controlSize(.small) }
            if let problem = session.problem {
                if problem == "denied" {
                    Text(text("Permission denied.","权限已被拒绝。")).foregroundStyle(DesktopWarning())
                } else if let issue = ExternalServiceState(rawValue:problem), issue != .unavailable {
                    Text(issue.message).foregroundStyle(DesktopWarning())
                } else {
                    Text(text("Check access, dates and the connection, then retry.","请核对权限、日期与连接后重试。"))
                        .foregroundStyle(DesktopWarning())
                }
            }
            if let receipt = session.receipt {
                AnalyticsNativeResult(page:page,receipt:receipt,turn:session.turn,select:{ id in
                    if access.resources.contains(id) { session.set("resource",to:id) }
                    else { review(id) }
                },canSelect:{ access.resources.contains($0) })
            }
        }
        .fixedSize(horizontal:false,vertical:true)
        .frame(maxWidth:.infinity,alignment:.leading)
        .environment(\.openURL,OpenURLAction { _ in .discarded })
    }

    private func button(_ name: String) -> some View {
        Button(page.localize(page.action(name)?.fieldName ?? name)) { session.read(name) }
            .disabled(session.prepare(name) == nil)
            .accessibilityIdentifier("analytics-"+access.source.rawValue+"-"+name)
    }

    private var filters: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(page.localize("@l10n:page."+access.source.rawValue+".scope"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            DesktopPicker(text("Days per period","每期天数"), selection: selection("days"),
                          options: ["7","14","28"].map { DesktopOption($0, $0) })
            Toggle(text("Choose an end date","指定截止日期"),isOn:Binding(
                get:{ !session.fields.text("endDate").isEmpty },set:{ enabled in
                    let day = CivilDate.calendar.date(byAdding:.day,value:-3,to:.now) ?? .now
                    session.set("endDate",to:enabled ? CivilDate.key(day) : "")
                })).toggleStyle(.switch)
            if let date = CivilDate.parse(session.fields.text("endDate")) {
                DatePicker(text("Through","截至"),selection:Binding(get:{ date },
                    set:{ session.set("endDate",to:CivilDate.key($0)) }),displayedComponents:.date)
                    .environment(\.calendar,CivilDate.calendar)
                    .environment(\.locale,Locale(identifier:chinese ? "zh-Hans":"en"))
            }
            if ga {
                DesktopPicker(text("Traffic","流量"), selection: selection("traffic"), options: [
                    .init("organic", "google / organic"),
                    .init("all", text("All traffic","全部流量"))
                ])
            }
            if report && session.fields.text("keyword").isEmpty { button("report") }
            if details {
                let label = text("Exact query for both periods (optional)","两期完全匹配的关键词（可选）")
                Text(label).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                TextField(label,text:selection("keyword")).accessibilityLabel(label)
                    .desktopInput()
                if !session.fields.text("keyword").isEmpty {
                    if session.prepare("details") == nil {
                        Text(text("Use up to 256 UTF-8 bytes without surrounding whitespace or control characters.",
                                  "请勿使用首尾空白或控制字符，最多 256 个 UTF-8 字节。"))
                    }
                    Button(text("Clear query","清除关键词")) { session.set("keyword",to:"") }
                }
                Text(text("Running details sends the query to Google Search Console.",
                          "查询明细时会将关键词发送到 Google Search Console。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                button("details")
            }
        }
    }
}

/// Directory rows can open a review. They cannot enable a grant themselves.
@MainActor
private struct AnalyticsResourceReview: Identifiable {
    let id = UUID()
    let editor: ComponentBindingSession
    let draft: BindingDraft

    init?(_ session: AnalyticsNativeSession, client: ComponentClient, id: String) {
        let source = session.access.source.rawValue
        guard !session.locked, let receipt = session.receipt, receipt.request.listing,
              receipt.rows.contains(where:{ $0.text("resource").utf8.elementsEqual(id.utf8) }),
              let revision = client.revision,
              let connector = client.bindings.first(where:{ $0["id"] == session.binding["connector"] }),
              let item = client.installations.first(where:{ $0["id"] == session.binding["installation"] }),
              let entry = item["manifest"]?.items("connectors").first(where:{ $0.fieldID == source }),
              let selector = ServiceResourceSelection(connector:item["connectors"]?[source],entry:source,installation:item.fieldID),
              selector.validID(id),
              let editor = ComponentBindingSession(client:client,revision:revision,item:item,entry:entry,
                                                   kind:"connector",existing:connector) else { return nil }
        self.editor = editor
        var updated = editor.draft
        let ids = connector.strings("resources")
        if !ids.contains(id) {
            updated.value = updated.value.updating("resources",.array((ids+[id]).map(ComponentJSON.string)))
                .updating("eligible",.bool(false))
        }
        draft = updated
    }
}

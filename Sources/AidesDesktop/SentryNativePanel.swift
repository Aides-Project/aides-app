import AidesCore
import SwiftUI

struct SentryNativePanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    @ViewState private var session: SentryNativeSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()

    static func applies(_ binding: ComponentJSON, client: ComponentClient) -> Bool {
        guard binding.text("kind") == "view" else { return false }
        return client.installations.contains {
            $0["id"] == binding["installation"] && $0["manifest"]?.fieldID == "sentry"
        } || client.bindings.contains { $0["id"] == binding["connector"] && $0.text("entry") == "sentry" }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(verbatim:title).desktopUIFont(.title2,weight:.semibold)
                Spacer()
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            if ChatSession(workspace) == nil {
                Text(L10n.text("Offline"))
            } else if let session, session.current {
                SentryNativeContent(session:session)
                    .id(ObjectIdentifier(session))
                    .task {
                        try? await Task.sleep(for:.seconds(max(0,session.deadline.timeIntervalSinceNow)))
                        if !Task.isCancelled { session.close() }
                    }
                    .sheet(isPresented:Binding(get:{ session.pending != nil },set:{ shown in
                        if !shown, let pending = session.pending { session.decide(pending,allow:false) }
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
            } else if failed || session != nil {
                let language = AppLanguage.match(client.componentPreferences ?? ComponentCopy.preferred)
                Text(L10n.text("Check the Sentry connection, project, environment and read access in Area settings, then reload.", language: language))
                Button(L10n.text("Reload")) { reload = UUID() }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .task(id:ChatSession(workspace)) { await load() }
        .id(reload)
        .onChange(of:client.epoch) { reload = UUID() }
        .onChange(of:session?.current) { if $1 == false { session?.close() } }
        .onDisappear { session?.close(); session = nil }
    }

    private func load() async {
        session?.close()
        session = nil
        failed = false
        guard !workspace.isPreview, let context = ChatSession(workspace), context.device != nil,
              workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID"),
              SentryNativeAccess(client,binding:binding) != nil else { failed = true; return }
        let epoch = client.epoch
        do {
            let response = try await client.pageRequest("page",binding:binding)
            let item = client.installations.first { $0["id"] == binding["installation"] }
            let page = try ComponentPage(response["page"] ?? .null,tables:item?["locales"]?.objectValue ?? [:],
                                         preferences:client.componentPreferences)
            guard !Task.isCancelled, client.epoch == epoch, context == ChatSession(workspace) else { return }
            session = SentryNativeSession(client:client,binding:binding,page:page,
                connected:{ [workspace,client] in
                    context == ChatSession(workspace) &&
                        workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID")
                },
                linksFor:{ [workspace,client,binding] action,data,key in
                    ComponentServiceLinks(workspace:workspace,client:client,binding:binding,
                                          action:action,result:data,approval:key)
                })
            failed = session == nil
        } catch { if !Task.isCancelled { failed = true } }
    }
}

struct SentryNativeContent: View {
    let session: SentryNativeSession
    private var query: SentryNativeQuery { session.query }
    private var language: AppLanguage { session.language }
    private var locale: Locale { L10n.locale }
    private func date(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date:.abbreviated,time:.standard,locale:locale,timeZone:.gmt))
    }
    private func number(_ n: Int) -> String { n.formatted(.number.locale(locale)) }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            let parts = query.resource.components(separatedBy:"/")
            Text(verbatim:session.access.label)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).help(session.access.account)
            NativeReportLine {
                Text(verbatim: L10n.text("Organization \(parts[0])", language: language))
                Text(verbatim: L10n.text("Project \(parts[1])", language: language))
                Text(verbatim: L10n.text("Environment \(parts[2])", language: language))
            }.desktopUIFont(.headline)
            filters
            if session.busy { ProgressView().controlSize(.small) }
            if !session.notice.isEmpty {
                Text(notice).foregroundStyle(DesktopSecondary())
            }
            if let until = session.retry {
                Text(L10n.text("Retry after \(date(until)) UTC.", language: language))
            }
            if let result = session.result { results(result) }
        }
        .disabled(session.locked)
        .fixedSize(horizontal:false,vertical:true)
        .task(id:session.expiry) { await expire(session.expiry) }
        .task(id:session.retry) { await expire(session.retry) }
    }

    private func expire(_ deadline: Date?) async {
        guard let deadline else { return }
        try? await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow)))
        if !Task.isCancelled { session.expire() }
    }

    @ViewBuilder private var filters: some View {
        let window = L10n.text("Time window (UTC)", language: language)
        DesktopPicker(window, selection: Binding(get: { query.days }, set: { session.edit(days: $0, version: query.version) }),
                      options: [DesktopOption(1, L10n.text("Last 24 hours", language: language))] + [7,14,30].map { day in
            DesktopOption(day, L10n.plural("sentry.window.days", count: day, language: language))
        })
        .accessibilityIdentifier("sentry-window")
        if session.access.allowed.contains("issues") {
            let version = L10n.text("First release (optional)", language: language)
            VStack(alignment:.leading,spacing:5) {
                Text(version)
                TextField(version,text:Binding(get:{ query.version },set:{ session.edit(days:query.days,version:$0) }),
                          prompt:Text(verbatim:"app@1.2.3"))
                    .desktopInput()
                    .accessibilityIdentifier("sentry-first-release")
                    .onSubmit { session.read("issues",first:true) }
                if !query.validVersion {
                    Text(L10n.text("Enter a release like 1.2.3 or a full lowercase commit SHA.", language: language)).foregroundStyle(DesktopWarning())
                }
            }
            Button(L10n.text("Find frequent errors", language: language)) { session.read("issues",first:true) }
                .disabled(!query.validVersion || session.retry != nil)
                .accessibilityIdentifier("sentry-issues")
        }
        if session.access.allowed.contains("trend") {
            Button(L10n.text("Compare unresolved issues", language: language)) { session.read("trend") }
                .disabled(session.retry != nil)
                .accessibilityIdentifier("sentry-trend")
            Text(L10n.text("Compare activity in two equal windows across all releases. Only issues still unresolved today count.", language: language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
    }

    private var notice: String {
        switch session.notice {
        case "offline": L10n.text("Sentry is offline. Check your connection.", language: language)
        case "forbidden": L10n.text("Check project access and reconnect in Area settings.", language: language)
        case "denied": L10n.text("Request declined.", language: language)
        case "empty" where session.result?.operation == "trend":
            L10n.text("No comparison for this window. Try a wider window.", language: language)
        case "empty": L10n.text("No matching errors. Try a wider window or clear the release filter.", language: language)
        case "partial": L10n.text("Incomplete results. Try a shorter window. Missing values are unknown.", language: language)
        case "rateLimited": L10n.text("Sentry has limited requests. Wait before retrying.", language: language)
        case "expired": L10n.text("Results expired. Run a new query.", language: language)
        case "unavailable": L10n.text("Data unavailable. Check access and refresh the list.", language: language)
        default: ExternalServiceState(rawValue: session.notice)?.message ??
            L10n.text("Could not verify the result. Check your connection and retry.", language: language)
        }
    }

    @ViewBuilder private func results(_ result: SentryNativeResult) -> some View {
        Divider()
        Text(L10n.text("Updated \(date(result.fetched)) UTC", language: language))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        Text(verbatim: L10n.text("\(date(result.start)) – \(date(result.end)) UTC", language: language))
        if result.operation == "trend" {
            if let row = result.rows.first, let a = row["current"]?.intValue, let b = row["previous"]?.intValue {
                NativeReportLine {
                    Text(L10n.text("Current \(number(a))", id: "sentry.trend.current", language: language))
                    Text(L10n.text("Previous \(number(b))", id: "sentry.trend.previous", language: language))
                    Text(L10n.text("Change \(number(a-b))", id: "sentry.trend.change", language: language))
                }.desktopUIFont(.headline).monospacedDigit()
                let previous = result.start.addingTimeInterval(-Double(query.days * 86400))
                Text(L10n.text("Previous window from \(date(previous)) UTC. Each issue counts once per window. Past resolution status is unknown.", language: language))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        } else {
            if result.operation == "issues", !result.rows.isEmpty {
                if !session.access.allowed.contains("detail") {
                    Text(L10n.text("Enable issue details in Area settings to inspect a result.", language: language))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                NativeReportLine {
                    Text(L10n.text("Unresolved errors by frequency", language: language)).desktopUIFont(.headline)
                    Text(L10n.text("Page \(number(query.page))", language: language)).desktopUIFont(.caption)
                }
            }
            ForEach(result.rows.indices,id:\.self) { index in
                let row = result.rows[index]
                Divider()
                issue(row,detail:result.operation == "detail")
                if let links = session.links {
                    ForEach(["link","github","vercel"],id:\.self) { name in
                        if let target = links.destination(column:name,item:row,index:index) {
                            ServiceLinkButton(context:links,target:target).id(links.approval + name)
                        }
                    }
                }
            }
            navigation(result)
        }
    }

    @ViewBuilder private func navigation(_ result: SentryNativeResult) -> some View {
        if result.operation == "detail" || !["ok","empty","partial"].contains(result.status) {
            Button(L10n.text("Reload page \(number(query.page))", language: language)) { session.read("issues") }
                .disabled(session.retry != nil)
        } else {
            NativeReportLine {
                if query.page > 1 {
                    Button(L10n.text("Previous page", language: language)) { session.turn(query.page - 1) }
                }
                if let next = result.next {
                    Button(L10n.text("Next page", language: language)) { session.turn(next) }
                }
            }
        }
    }

    private func kind(_ value: String) -> String {
        switch value {
        case "new": L10n.text("New", id: "sentry.issue.new", language: language)
        case "ongoing": L10n.text("Ongoing", language: language)
        case "regression": L10n.text("Regression", language: language)
        default: L10n.text("Unclassified", language: language)
        }
    }

    @ViewBuilder private func issue(_ row: ComponentJSON, detail: Bool) -> some View {
        NativeReportLine {
            Text(verbatim:"#" + row.fieldID).desktopUIFont(.headline)
            Text(kind(row.text("kind"))).desktopUIFont(.callout)
        }
        if let count = row["count"]?.intValue, let first = SentryNativeResult.date(row["firstSeen"]),
           let last = SentryNativeResult.date(row["lastSeen"]) {
            Text(L10n.plural("sentry.issue.occurrences", count: count, language: language))
            Text(L10n.text("First seen \(date(first)) UTC\nLast seen \(date(last)) UTC", language: language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if detail {
            release(row)
        } else if session.access.allowed.contains("detail") {
            Button(L10n.text("Inspect issue", language: language)) { session.read("detail",issue:row.fieldID) }
                .accessibilityLabel(L10n.text("Inspect issue \(row.fieldID)", language: language))
        }
    }

    @ViewBuilder private func release(_ row: ComponentJSON) -> some View {
        let unavailable = L10n.text("Unavailable", language: language)
        let first = row["firstRelease"]?.stringValue ?? unavailable
        let latest = row["release"]?.stringValue ?? unavailable
        Text(verbatim: L10n.text("First release \(first)", language: language))
        Text(verbatim: L10n.text("Latest matching release \(latest)", language: language))
        if let event = SentryNativeResult.date(row["eventDate"]) {
            Text(L10n.text("Latest event \(date(event)) UTC", language: language))
        }
        switch row.text("association") {
        case "deployment": Text(L10n.text("Mapped GitHub commit and Vercel deployment", language: language))
        case "commit": Text(L10n.text("Mapped GitHub commit", language: language))
        default: Text(L10n.text("No verified mapping", language: language))
        }
        Text(L10n.text("A match cannot establish the cause. Browser access is checked separately.", language: language))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        if let commit = row["commit"]?.stringValue {
            DisclosureGroup(L10n.text("Commit SHA", language: language)) {
                Text(verbatim:commit).desktopCodeFont().textSelection(.enabled)
            }
        }
        DisclosureGroup(L10n.text("Redacted stack positions", language: language)) {
            frames(row, unavailable: unavailable)
        }
    }

    @ViewBuilder private func frames(_ row: ComponentJSON, unavailable: String) -> some View {
        if row.items("frames").isEmpty { Text(unavailable) }
        ForEach(row.items("frames").indices,id:\.self) { index in
            let frame = row.items("frames")[index]
            let line = frame["line"]?.intValue.map(String.init) ?? "—"
            let col = frame["column"]?.intValue.map(String.init) ?? "—"
            let app = frame["inApp"]?.boolValue.map { $0 ? L10n.text("Yes", language: language) : L10n.text("No", language: language) } ?? "—"
            NativeReportLine {
                Text(verbatim:"#\(index+1)")
                Text(L10n.text("Line \(line)", language: language))
                Text(L10n.text("Column \(col)", language: language))
                Text(L10n.text("In app \(app)", language: language))
            }.desktopUIFont(.callout)
        }
    }
}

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
                let order = ComponentCopy.order(client.componentPreferences ?? ComponentCopy.preferred)
                Text(order.first { ["en","zh-Hans"].contains($0) } == "zh-Hans" ?
                    "请在领域设置中核对 Sentry 连接、项目、环境和读取权限，再重新加载。" :
                    "Check the Sentry connection, project, environment and read access in Area settings, then reload.")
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
    private func t(_ english: String,_ chinese: String) -> String { session.chinese ? chinese : english }
    private var locale: Locale { Locale(identifier:t("en-US","zh-Hans")) }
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
                Text(verbatim:t("Organization \(parts[0])","组织 \(parts[0])"))
                Text(verbatim:t("Project \(parts[1])","项目 \(parts[1])"))
                Text(verbatim:t("Environment \(parts[2])","环境 \(parts[2])"))
            }.desktopUIFont(.headline)
            filters
            if session.busy { ProgressView().controlSize(.small) }
            if !session.notice.isEmpty {
                Text(notice).foregroundStyle(DesktopSecondary())
            }
            if let until = session.retry {
                Text(t("Retry after \(date(until)) UTC.","请在 UTC \(date(until)) 后重试。"))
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
        let window = t("Time window (UTC)","时间范围（UTC）")
        DesktopPicker(window, selection: Binding(get: { query.days }, set: { session.edit(days: $0, version: query.version) }),
                      options: [DesktopOption(1, t("Last 24 hours","过去 24 小时"))] + [7,14,30].map { day in
            DesktopOption(day, t("Last \(day) days","过去 \(day) 天"))
        })
        .accessibilityIdentifier("sentry-window")
        if session.access.allowed.contains("issues") {
            let version = t("First release (optional)","首次版本（可选）")
            VStack(alignment:.leading,spacing:5) {
                Text(version)
                TextField(version,text:Binding(get:{ query.version },set:{ session.edit(days:query.days,version:$0) }),
                          prompt:Text(verbatim:"app@1.2.3"))
                    .desktopInput()
                    .accessibilityIdentifier("sentry-first-release")
                    .onSubmit { session.read("issues",first:true) }
                if !query.validVersion {
                    Text(t("Enter a release like 1.2.3 or a full lowercase commit SHA.",
                           "请输入类似 1.2.3 的版本号或完整的小写提交 SHA。")).foregroundStyle(DesktopWarning())
                }
            }
            Button(t("Find frequent errors","查询高频错误")) { session.read("issues",first:true) }
                .disabled(!query.validVersion || session.retry != nil)
                .accessibilityIdentifier("sentry-issues")
        }
        if session.access.allowed.contains("trend") {
            Button(t("Compare unresolved issues","比较未解决问题数")) { session.read("trend") }
                .disabled(session.retry != nil)
                .accessibilityIdentifier("sentry-trend")
            Text(t("Compare activity in two equal windows across all releases. Only issues still unresolved today count.",
                   "比较所有版本在相邻两期的活跃情况，仅统计目前仍未解决的问题。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
    }

    private var notice: String {
        switch session.notice {
        case "offline": t("Sentry is offline. Check your connection.","无法连接 Sentry，请检查网络。")
        case "forbidden": t("Check project access and reconnect in Area settings.","请核对项目权限并在领域设置中重新连接。")
        case "denied": t("Request declined.","请求已拒绝。")
        case "empty" where session.result?.operation == "trend":
            t("No comparison for this window. Try a wider window.", "此区间没有可比较的数据，请扩大时间范围。")
        case "empty": t("No matching errors. Try a wider window or clear the release filter.","没有匹配的错误，请扩大时间范围或清空版本筛选。")
        case "partial": t("Incomplete results. Try a shorter window. Missing values are unknown.","结果不完整，请缩短时间范围。缺失的值无法确定。")
        case "rateLimited": t("Sentry has limited requests. Wait before retrying.","Sentry 已限制请求频率，请稍后重试。")
        case "expired": t("Results expired. Run a new query.","结果已过期，请重新查询。")
        case "unavailable": t("Data unavailable. Check access and refresh the list.","数据不可用，请核对权限并刷新列表。")
        default: ExternalServiceState(rawValue: session.notice)?.message ??
            t("Could not verify the result. Check your connection and retry.","无法验证结果，请检查连接并重试。")
        }
    }

    @ViewBuilder private func results(_ result: SentryNativeResult) -> some View {
        Divider()
        Text(t("Updated \(date(result.fetched)) UTC","更新于 \(date(result.fetched)) UTC"))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        Text(verbatim:date(result.start) + " – " + date(result.end) + " UTC")
        if result.operation == "trend" {
            if let row = result.rows.first, let a = row["current"]?.intValue, let b = row["previous"]?.intValue {
                NativeReportLine {
                    Text(t("Current \(number(a))","本期 \(number(a))"))
                    Text(t("Previous \(number(b))","上期 \(number(b))"))
                    Text(t("Change \(number(a-b))","变化 \(number(a-b))"))
                }.desktopUIFont(.headline).monospacedDigit()
                let previous = result.start.addingTimeInterval(-Double(query.days * 86400))
                Text(t("Previous window from \(date(previous)) UTC. Each issue counts once per window. Past resolution status is unknown.",
                       "上期从 \(date(previous)) UTC 开始，每期分别去重，无法还原当时的解决状态。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        } else {
            if result.operation == "issues", !result.rows.isEmpty {
                if !session.access.allowed.contains("detail") {
                    Text(t("Enable issue details in Area settings to inspect a result.",
                           "要查看问题详情，请先在领域设置中启用相应权限。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                }
                NativeReportLine {
                    Text(t("Unresolved errors by frequency","按频次排列的未解决错误")).desktopUIFont(.headline)
                    Text(t("Page \(query.page)","第 \(query.page) 页")).desktopUIFont(.caption)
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
            Button(t("Reload page \(query.page)","重新查询第 \(query.page) 页")) { session.read("issues") }
                .disabled(session.retry != nil)
        } else {
            NativeReportLine {
                if query.page > 1 {
                    Button(t("Previous page","上一页")) { session.turn(query.page - 1) }
                }
                if let next = result.next {
                    Button(t("Next page","下一页")) { session.turn(next) }
                }
            }
        }
    }

    private func kind(_ value: String) -> String {
        switch value {
        case "new": t("New","新增")
        case "ongoing": t("Ongoing","持续")
        case "regression": t("Regression","回归")
        default: t("Unclassified","分类未知")
        }
    }

    @ViewBuilder private func issue(_ row: ComponentJSON, detail: Bool) -> some View {
        NativeReportLine {
            Text(verbatim:"#" + row.fieldID).desktopUIFont(.headline)
            Text(kind(row.text("kind"))).desktopUIFont(.callout)
        }
        if let count = row["count"]?.intValue, let first = SentryNativeResult.date(row["firstSeen"]),
           let last = SentryNativeResult.date(row["lastSeen"]) {
            Text(t("Sentry reported \(number(count)) occurrences","Sentry 记录了 \(number(count)) 次"))
            Text(t("First seen \(date(first)) UTC\nLast seen \(date(last)) UTC",
                   "首次发生 \(date(first)) UTC\n最近发生 \(date(last)) UTC"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if detail {
            release(row)
        } else if session.access.allowed.contains("detail") {
            Button(t("Inspect issue","查看问题详情")) { session.read("detail",issue:row.fieldID) }
                .accessibilityLabel(t("Inspect issue \(row.fieldID)","查看问题 \(row.fieldID) 的详情"))
        }
    }

    @ViewBuilder private func release(_ row: ComponentJSON) -> some View {
        let unavailable = t("Unavailable","不可用")
        let first = row["firstRelease"]?.stringValue ?? unavailable
        let latest = row["release"]?.stringValue ?? unavailable
        Text(verbatim:t("First release \(first)","首次版本 \(first)"))
        Text(verbatim:t("Latest matching release \(latest)","最新匹配版本 \(latest)"))
        if let event = SentryNativeResult.date(row["eventDate"]) {
            Text(t("Latest event \(date(event)) UTC","最近事件 \(date(event)) UTC"))
        }
        switch row.text("association") {
        case "deployment": Text(t("Mapped GitHub commit and Vercel deployment","已匹配 GitHub 提交与 Vercel 部署"))
        case "commit": Text(t("Mapped GitHub commit","已匹配 GitHub 提交"))
        default: Text(t("No verified mapping","无已核实的映射"))
        }
        Text(t("A match cannot establish the cause. Browser access is checked separately.",
               "关联不能证明故障原因。浏览器访问权限另行核验。"))
            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        if let commit = row["commit"]?.stringValue {
            DisclosureGroup(t("Commit SHA","提交 SHA")) {
                Text(verbatim:commit).desktopCodeFont().textSelection(.enabled)
            }
        }
        DisclosureGroup(t("Redacted stack positions","已脱敏的栈帧位置")) {
            frames(row, unavailable: unavailable)
        }
    }

    @ViewBuilder private func frames(_ row: ComponentJSON, unavailable: String) -> some View {
        if row.items("frames").isEmpty { Text(unavailable) }
        ForEach(row.items("frames").indices,id:\.self) { index in
            let frame = row.items("frames")[index]
            let line = frame["line"]?.intValue.map(String.init) ?? "—"
            let col = frame["column"]?.intValue.map(String.init) ?? "—"
            let app = frame["inApp"]?.boolValue.map { $0 ? t("Yes","是") : t("No","否") } ?? "—"
            NativeReportLine {
                Text(verbatim:"#\(index+1)")
                Text(t("Line \(line)","行 \(line)"))
                Text(t("Column \(col)","列 \(col)"))
                Text(t("In app \(app)","应用内 \(app)"))
            }.desktopUIFont(.callout)
        }
    }
}

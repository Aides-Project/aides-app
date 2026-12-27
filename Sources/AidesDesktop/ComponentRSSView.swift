import AidesCore
import SwiftUI

struct RSSContent: View {
    let page: ComponentPage
    let snapshot: RSSSnapshot
    let result: ComponentJSON?
    let perform: (String,ComponentJSON) -> Void
    @ViewState private var query = ""
    @FocusState private var searching: Bool
    @ViewState private var unreadOnly = false
    @ViewState private var favoritesOnly = false
    @ViewState private var group = ""
    @ViewState private var retain = true
    @ViewState private var editing = false
    private var reader: RSSReader { snapshot.reader }
    private func text(_ key: String) -> String { page.copy.message("ui." + key) ?? "—" }

    private func date(_ raw:String) -> String {
        guard let stamp = try? Date(raw,strategy:.iso8601) else { return raw }
        var format = Date.FormatStyle(date:.abbreviated,time:.shortened)
            .locale(L10n.locale)
        format.timeZone = TimeZone(secondsFromGMT:0) ?? .gmt
        return stamp.formatted(format) + " UTC"
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:reader.source).desktopUIFont(.callout).textSelection(.enabled)
                .foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            summary
            if !reader.widget { controls }
            let rows = snapshot.filtered(query.trimmed,unread: snapshot.marks != nil && unreadOnly,
                                         favorites: snapshot.marks != nil && favoritesOnly)
            if rows.isEmpty && !snapshot.rows.isEmpty {
                Text(text("label.noMatch")).foregroundStyle(DesktopSecondary())
                Button(ccText("Clear filters", "清除筛选条件")) {
                    query = ""
                    unreadOnly = false
                    favoritesOnly = false
                }
            }
            ForEach(rows,id:\.fieldID) { row in
                if reader.widget {
                    Text(verbatim:row.text("title")).lineLimit(2)
                        .desktopUIFont(.body,weight:snapshot.marks != nil && snapshot.marks?[row.fieldID]?.flag("read") != true ? .semibold : .regular)
                } else { article(row) }
            }
        }
        .desktopUIFont(.body)
        .buttonStyle(.desktopFlat)
        .onChange(of: snapshot.marks == nil) {
            if snapshot.marks == nil { unreadOnly = false; favoritesOnly = false }
        }
        .environment(\.layoutDirection,page.copy.direction)
        .frame(maxWidth:.infinity,alignment:.leading)
        .onChange(of:snapshot.feed,initial:true) { resetGroup() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(reader.widget ? "rss-widget" : "rss-reader")
    }

    @ViewBuilder private var summary: some View {
        let status = snapshot.cache.text("status")
        if let count = snapshot.unread {
            HStack { Text(text("label.unread")); Text(verbatim: String(count)) }
                .desktopUIFont(reader.widget ? .title2 : .headline,weight:.semibold).monospacedDigit()
        } else if !snapshot.rows.isEmpty {
            Text(text("label.unknownRead")).foregroundStyle(DesktopSecondary())
        }
        if reader.widget {
            Text(text("help.widget")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        if !snapshot.cache.text("asOf").isEmpty {
            ServiceFacts([text("label.asOf"), date(snapshot.cache.text("asOf"))])
        }
        if snapshot.cache.flag("stale") && !snapshot.rows.isEmpty {
            Label(text("status.stale"),systemImage:"clock").foregroundStyle(DesktopWarning())
        }
        if status != "ok" {
            Text(text("status." + status)).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if let result, result.text("source") == reader.source,
           ["rateLimited","unavailable"].contains(result.text("status")), result.text("status") != status {
            Text(text("status." + result.text("status"))).foregroundStyle(DesktopWarning())
        }
    }

    private func resetGroup() {
        group = snapshot.feed?.text("group") ?? ""
        retain = snapshot.feed?.flag("retain") ?? true
        editing = false
    }

    @ViewBuilder private var controls: some View {
        if reader.allowed.contains("timeline") {
            Button { perform("timeline",.null) } label: {
                Label(text("action.timeline"),systemImage:"arrow.clockwise")
            }.buttonStyle(.desktopFlatProminent).accessibilityIdentifier("rss-refresh")
        }
        if !reader.allowed.isSuperset(of:["timeline","article","feeds","marks"]) {
            Text(text("label.restricted")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        if snapshot.groupLoaded {
            let name = snapshot.feed?.text("group") ?? ""
            DisclosureGroup(isExpanded:$editing) {
                VStack(alignment:.leading,spacing:10) {
                    if reader.allowed.contains("save-feed") {
                        DesktopEditableField(text("label.group"), text: $group).help(text("label.groupHelp"))
                        Toggle(text("label.retained"),isOn:$retain).toggleStyle(.switch)
                        let invalid = group.count > 80 || !ComponentContentText.safe(group,multiline:false)
                        if invalid {
                            Text(ccText("Use a single line of up to 80 characters.", "请在一行内输入不超过 80 个字符。"))
                                .foregroundStyle(DesktopWarning()).desktopUIFont(.callout)
                        }
                        Button(text("action.saveFeed")) {
                            perform("save-feed",.object(["group":.string(group),"retain":.bool(retain)]))
                        }.disabled(invalid || (snapshot.feed != nil && group.trimmed == name && retain == snapshot.feed?.flag("retain")))
                    } else { Text(text("label.restricted")).foregroundStyle(DesktopSecondary()) }
                    if reader.allowed.contains("delete-feed"), snapshot.feed != nil {
                        Button(text("action.deleteFeed"),role:.destructive) { perform("delete-feed",.null) }
                    }
                }.padding(.vertical,8)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(text("label.group"))
                    if !name.isEmpty { Text(verbatim: name).foregroundStyle(DesktopSecondary()) }
                }
            }
        }
        if !snapshot.rows.isEmpty {
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(text("label.query"),text:$query).textFieldStyle(.plain).focused($searching)
                    .accessibilityIdentifier("rss-query")
                DesktopClearSearch(text: $query) { searching = true }
            }.desktopInput(.search)
            if snapshot.marks != nil {
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:18) { filters }.fixedSize()
                    VStack(alignment:.leading,spacing:8) { filters }
                }
            }
        }
    }

    @ViewBuilder private var filters: some View {
        Toggle(text("label.unreadOnly"),isOn:$unreadOnly).toggleStyle(.switch)
        Toggle(text("label.favoritesOnly"),isOn:$favoritesOnly).toggleStyle(.switch)
    }

    private func article(_ row: ComponentJSON) -> some View {
        let mark = snapshot.marks?[row.fieldID]
        let read = mark?.flag("read") == true
        let star = mark?.flag("favorite") == true
        return VStack(alignment:.leading,spacing:7) {
            Divider()
            Text(verbatim:row.text("title")).desktopUIFont(.headline,weight:read ? .regular : .semibold)
                .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            Text(verbatim:row.text("date").isEmpty ? text("label.noDate") : date(row.text("date")))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            if !row.text("summary").isEmpty {
                Text(verbatim:row.text("summary")).desktopContentFont()
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            }
            if !row.text("link").isEmpty {
                DisclosureGroup(ccText("Article URL", "文章地址")) {
                    Text(verbatim:row.text("link")).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                }.desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { articleActions(row, mark: mark, read: read, star: star) }.fixedSize()
                VStack(alignment: .leading, spacing: 6) { articleActions(row, mark: mark, read: read, star: star) }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private func articleActions(_ row: ComponentJSON, mark: ComponentJSON?, read: Bool, star: Bool) -> some View {
        if reader.allowed.contains("article") {
            Button(text("action.article")) { perform("article",row) }.accessibilityIdentifier("rss-open-" + row.fieldID)
        }
        if snapshot.marks != nil {
            markButton("read",read ? "checkmark.circle.fill" : "circle",
                       text(read ? "label.markUnread" : "label.read"),row)
            markButton("favorite",star ? "star.fill" : "star",
                       text(star ? "label.unfavorite" : "label.favorite"),row)
            if reader.allowed.contains("delete-mark"), mark != nil {
                DesktopActionMenu(iconOnly: true) {
                    Button(text("action.deleteMark"),role:.destructive) { perform("delete-mark",row) }
                } label: {
                    Label(text("action.deleteMark"),systemImage:"ellipsis.circle")
                }.help(text("action.deleteMark"))
            }
        }
    }

    private func markButton(_ key:String, _ symbol:String, _ label:String, _ row:ComponentJSON) -> some View {
        Button { perform("save-mark",row.updating("toggle",.string(key))) } label: {
            Label(label,systemImage:symbol).frame(minWidth:24,minHeight:24)
        }.buttonStyle(DesktopIconButtonStyle()).labelStyle(.iconOnly).help(label)
            .disabled(!reader.allowed.contains("save-mark"))
            .accessibilityIdentifier("rss-" + key + "-" + row.fieldID)
    }
}

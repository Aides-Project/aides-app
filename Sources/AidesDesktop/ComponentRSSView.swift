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
            if !reader.widget { controls }
            summary
            let rows = snapshot.filtered(query.trimmed,unread:unreadOnly,favorites:favoritesOnly)
            if rows.isEmpty && !snapshot.rows.isEmpty {
                Text(text("label.noMatch")).foregroundStyle(DesktopSecondary())
            }
            ForEach(rows,id:\.fieldID) { row in
                if reader.widget {
                    Text(verbatim:row.text("title")).lineLimit(2)
                        .desktopUIFont(.body,weight:snapshot.marks != nil && snapshot.marks?[row.fieldID]?.flag("read") != true ? .semibold : .regular)
                } else { article(row) }
            }
        }
        .desktopUIFont(.body)
        .environment(\.layoutDirection,page.copy.direction)
        .frame(maxWidth:.infinity,alignment:.leading)
        .onChange(of:snapshot.feed,initial:true) { resetGroup() }
        .accessibilityIdentifier(reader.widget ? "rss-widget" : "rss-reader")
    }

    @ViewBuilder private var summary: some View {
        let status = snapshot.cache.text("status")
        if let count = snapshot.unread {
            Text(verbatim:text("label.unread") + " · " + String(count))
                .desktopUIFont(reader.widget ? .title2 : .headline,weight:.semibold).monospacedDigit()
        } else if !snapshot.rows.isEmpty {
            Text(text("label.unknownRead")).foregroundStyle(DesktopSecondary())
        }
        if reader.widget {
            Text(text("help.widget")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        if !snapshot.cache.text("asOf").isEmpty {
            Text(verbatim:text("label.asOf") + " · " + date(snapshot.cache.text("asOf")))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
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
            DisclosureGroup(name.isEmpty ? text("label.group") : text("label.group") + " · " + name,isExpanded:$editing) {
                VStack(alignment:.leading,spacing:10) {
                    if reader.allowed.contains("save-feed") {
                        DesktopEditableField(text("label.group"), text: $group).help(text("label.groupHelp"))
                        Toggle(text("label.retained"),isOn:$retain).toggleStyle(.switch)
                        Button(text("action.saveFeed")) {
                            perform("save-feed",.object(["group":.string(group),"retain":.bool(retain)]))
                        }.disabled(group.count > 80 || !ComponentContentText.safe(group,multiline:false))
                    } else { Text(text("label.restricted")).foregroundStyle(DesktopSecondary()) }
                    if reader.allowed.contains("delete-feed"), snapshot.feed != nil {
                        Button(text("action.deleteFeed"),role:.destructive) { perform("delete-feed",.null) }
                    }
                }.padding(.vertical,8)
            }
        }
        if !snapshot.rows.isEmpty {
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(text("label.query"),text:$query).textFieldStyle(.plain).focused($searching)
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
                Text(verbatim:row.text("link")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .textSelection(.enabled).lineLimit(2).help(row.text("link"))
            }
            HStack(spacing:12) {
                if reader.allowed.contains("article") {
                    Button(text("action.article")) { perform("article",row) }.accessibilityIdentifier("rss-open-" + row.fieldID)
                }
                if snapshot.marks != nil {
                    markButton("read",read ? "checkmark.circle.fill" : "circle",
                               text(read ? "label.markUnread" : "label.read"),row)
                    markButton("favorite",star ? "star.fill" : "star",
                               text(star ? "label.unfavorite" : "label.favorite"),row)
                    if reader.allowed.contains("delete-mark"), mark != nil {
                        Menu {
                            Button(text("action.deleteMark"),role:.destructive) { perform("delete-mark",row) }
                        } label: {
                            Label(text("action.deleteMark"),systemImage:"ellipsis.circle")
                        }.labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                    }
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func markButton(_ key:String, _ symbol:String, _ label:String, _ row:ComponentJSON) -> some View {
        Button { perform("save-mark",row.updating("toggle",.string(key))) } label: {
            Label(label,systemImage:symbol).frame(minWidth:24,minHeight:24)
        }.labelStyle(.iconOnly).buttonStyle(.plain).help(label)
            .disabled(!reader.allowed.contains("save-mark"))
            .accessibilityIdentifier("rss-" + key + "-" + row.fieldID)
    }
}

import AidesCore
import SwiftUI

struct RSSContent: View {
    let page: ComponentPage
    let snapshot: RSSSnapshot
    let result: ComponentJSON?
    let perform: (String,ComponentJSON) -> Void
    var stale = false
    @Environment(\.dashboardWidgetSize) private var widgetSize
    @Environment(\.dashboardWidgetPresentation) private var presentation
    @Environment(\.dashboardWidgetTitle) private var widgetTitle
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
        if reader.widget {
            let model = RSSWidgetFace.model(title: widgetTitle ?? page.title, size: widgetSize,
                                            presentation: presentation, copy: page.copy,
                                            snapshot: snapshot, result: result, stale: stale)
            WidgetFaceContent(model: model)
                .help([reader.source, date(snapshot.cache.text("asOf")), text("help.widget")]
                    .filter { !$0.isEmpty }.joined(separator: "\n"))
                .accessibilityHint(Text(verbatim: reader.source + "\n" + text("help.widget")))
                .environment(\.layoutDirection, page.copy.direction)
                .accessibilityIdentifier("rss-widget")
        } else {
            readerView
        }
    }

    private var readerView: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:reader.source).desktopUIFont(.callout).textSelection(.enabled)
                .foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            summary
            controls
            let rows = snapshot.filtered(query.trimmed,unread: snapshot.marks != nil && unreadOnly,
                                         favorites: snapshot.marks != nil && favoritesOnly)
            if rows.isEmpty && !snapshot.rows.isEmpty {
                Text(text("label.noMatch")).foregroundStyle(DesktopSecondary())
                Button(L10n.text("Clear filters", id: "componentRSSView.clearFilters")) {
                    query = ""
                    unreadOnly = false
                    favoritesOnly = false
                }
            }
            ForEach(rows,id:\.fieldID) { row in
                article(row)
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
        .accessibilityIdentifier("rss-reader")
    }

    @ViewBuilder private var summary: some View {
        let status = snapshot.cache.text("status")
        if let count = snapshot.unread {
            HStack { Text(text("label.unread")); Text(verbatim: String(count)) }
                .desktopUIFont(.headline,weight:.semibold).monospacedDigit()
        } else if !snapshot.rows.isEmpty {
            Text(text("label.unknownRead")).foregroundStyle(DesktopSecondary())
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
                            Text(L10n.text("Use a single line of up to 80 characters.", id: "componentRSSView.useASingleLineOfUpTo"))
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
                DisclosureGroup(L10n.text("Article URL")) {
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

/// Only the five-item cache and its independently authorized marks reach the
/// dashboard. An unread count never describes the whole feed.
enum RSSWidgetFace {
    static func model(title: String, size: WidgetGridSize, presentation: WidgetPresentation?,
                      copy: ComponentCopy, snapshot: RSSSnapshot, result: ComponentJSON?, stale: Bool = false) -> WidgetFaceModel {
        let reader = snapshot.reader
        let language = copy.controlLanguage
        func label(_ key: String, _ fallback: String) -> String {
            copy.message("ui." + key) ?? fallback
        }
        guard reader.widget, reader.allowed.contains("cached") else {
            return .init(title: title, size: size, state: .denied, language: language)
        }

        let cache = snapshot.cache
        let status = cache.text("status")
        let host = URL(string: reader.source)?.host ?? reader.source
        // Compact UTC dates still identify the cache day. The full timestamp
        // and exact subscription URL are available via the native help tag.
        let small = size == .small
        func stamp(_ raw: String, compact: Bool = false) -> String {
            guard let date = try? Date(raw, strategy: .iso8601) else { return raw }
            let iso = date.formatted(.iso8601)
            let dateTime = iso.prefix(16).dropFirst(compact ? 5 : 0)
            return dateTime.replacingOccurrences(of: "T", with: " ") + " UTC"
        }
        let timestamp = stamp(cache.text("asOf"), compact: small)
        let source = [host, timestamp].filter { !$0.isEmpty }
        if status == "empty" || snapshot.rows.isEmpty || !["ok", "partial"].contains(status) {
            let state: WidgetFaceState = status == "empty" || status == "ok" ? .empty : .error
            let reason: String
            switch status {
            case "ok", "empty": reason = L10n.text("No articles", id: "widget.rss.empty", language: language)
            case "rateLimited": reason = L10n.text("Feed rate limited", id: "widget.rss.limited", language: language)
            default: reason = L10n.text("Feed unavailable", id: "widget.rss.unavailable", language: language)
            }
            let caption = small || status == "ok" ? reason : label("status." + status, reason)
            return .init(title: title, size: size, state: state, message: ([caption] + source).joined(separator: "\n"),
                         language: language)
        }

        var notices: [String] = []
        if stale || cache.flag("stale") {
            let warning = L10n.text("May be stale", id: "widget.rss.stale", language: language)
            notices.append(small ? warning : label("status.stale", warning))
        }
        if status == "partial" { notices.append(label("status.partial", L10n.text("Partial feed", id: "widget.rss.partial", language: language))) }
        if let result, result.text("source") == reader.source,
           ["rateLimited", "unavailable"].contains(result.text("status")) {
            notices.append(label("status." + result.text("status"), L10n.text("Refresh failed", id: "widget.rss.failed", language: language)))
        }

        let marks = reader.allowed.contains("marks") ? snapshot.marks : nil
        let unread = label("label.unread", L10n.text("Unread", id: "widget.rss.unread", language: language))
        let known = marks != nil ? snapshot.unread : nil
        let heading = known != nil ? unread : label("label.unknownRead", L10n.text("Reading status unavailable", id: "widget.rss.unknown", language: language))
        let value = known.map { "\($0)/\(snapshot.rows.count)" } ?? "—"
        let summary = small ? heading + "\n" + host
            : [heading + "  " + host, timestamp].filter { !$0.isEmpty }.joined(separator: "\n")
        var rows = [WidgetFaceRow(title: summary, value: value, detail: small && !timestamp.isEmpty ? timestamp : nil)]
        for article in snapshot.rows {
            let published = article.text("date")
            let read = marks?[article.fieldID]?.flag("read") == true
            let status = marks == nil ? "—" : read ? (L10n.text("Read", id: "widget.rss.read", language: language)) : unread
            rows.append(WidgetFaceRow(title: article.text("title"), value: status,
                                      detail: published.isEmpty ? nil : stamp(published)))
        }
        return .init(title: title, size: size, rows: rows, message: notices.joined(separator: " "),
                     presentation: presentation, language: language)
    }
}

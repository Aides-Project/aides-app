import AidesCore
import SwiftUI

struct MastoNativeTimeline: View {
    let session: MastoNativeSession
    let words: MastoNativeWords
    @ViewState private var author = ""
    @ViewState private var query = ""

    var body: some View {
        if !session.access.allowed.isDisjoint(with:["home","bookmarks"]) {
            VStack(alignment:.leading,spacing:10) {
                Divider()
                Text(L10n.text("Filter the loaded page",
                    id: "component.masto.timeline.filter", language: words.language)).desktopUIFont(.headline)
                TextField(L10n.text("Author",
                    id: "component.masto.timeline.author", language: words.language),text:$author).desktopInput()
                TextField(L10n.text("Visible text",
                    id: "component.masto.timeline.visibleText", language: words.language),text:$query).desktopInput()
                if author.utf8.count > 320 || query.utf8.count > 512 {
                    Text(L10n.text("Use up to \(words.number(320)) bytes for the author and \(words.number(512)) for text.",
                        id: "component.masto.timeline.filterLimits", language: words.language))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
                ViewThatFits(in:.horizontal) {
                    HStack { actions }.fixedSize(horizontal:true,vertical:false)
                    VStack(alignment:.leading) { actions }
                }
                if let result = session.result, session.operation != "post" {
                    Text(verbatim:result.text("asOf")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    if ["home","bookmarks"].contains(session.operation) { pagination }
                    let items = session.rows
                    ForEach(items.indices,id:\.self) { index in
                        row(items[index],index:index)
                    }
                }
            }
            .fixedSize(horizontal:false,vertical:true)
        } else {
            Text(L10n.text("To browse, enable Home or Bookmarks for this account in Area settings.",
                id: "component.masto.timeline.enable", language: words.language)).foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private var actions: some View {
        ForEach(["home","bookmarks"],id:\.self) { name in
            if session.access.allowed.contains(name) {
                Button(name == "home"
                    ? L10n.text("Home timeline", id: "component.masto.timeline.homeAction", language: words.language)
                    : L10n.text("My bookmarks", id: "component.masto.timeline.bookmarksAction", language: words.language)) {
                    session.list(name,author:author,query:query)
                }
                .disabled(author.utf8.count > 320 || query.utf8.count > 512)
                .accessibilityIdentifier("mastodon-" + name)
            }
        }
        if !author.isEmpty || !query.isEmpty {
            Button(L10n.text("Clear filters",
                id: "component.masto.timeline.clearFilters", language: words.language)) { author = ""; query = "" }
        }
    }

    private var pagination: some View {
        let number = session.pageNumber
        let name = session.operation == "home"
            ? L10n.text("Home", id: "component.masto.timeline.home", language: words.language)
            : L10n.text("Bookmarks", id: "component.masto.bookmarks", language: words.language)
        let changed = session.filters != ["author":author,"query":query]
        return VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(verbatim: name).desktopUIFont(.headline)
                Text(L10n.text("Page \(words.number(number))", id: "component.masto.timeline.page", language: words.language))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if changed {
                Text(L10n.text("Filters changed. Reload Home or Bookmarks to apply.",
                    id: "component.masto.timeline.changed", language: words.language))
            } else {
                HStack {
                    if number > 1 {
                        Button(L10n.text("Previous", id: "component.masto.timeline.previous", language: words.language)) {
                            session.list(session.operation, author: author, query: query, page: number - 1)
                        }
                    }
                    if number < 10, session.result?.text("next") == String(number+1) {
                        Button(L10n.text("Next", id: "component.masto.timeline.next", language: words.language)) {
                            session.list(session.operation, author: author, query: query, page: number + 1)
                        }
                    }
                }
            }
        }
    }

    private func row(_ item: ComponentJSON, index: Int) -> some View {
        let warned = item.flag("sensitive") || !item.text("warning").isEmpty
        return VStack(alignment:.leading,spacing:6) {
            Divider()
            Text(verbatim:item.text("author")).desktopUIFont(.headline)
            ServiceFacts([words.audience(item.text("visibility")), item.text("language"), item.text("updated")])
            if session.operation == "detail" {
                Text(verbatim: L10n.text("Post #\(item.fieldID)", id: "component.masto.post.id", language: words.language))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).textSelection(.enabled)
            }
            if item.flag("bookmarked") {
                Label(L10n.text("Bookmarked", id: "component.masto.post.bookmarked", language: words.language),
                      systemImage: "bookmark.fill")
            }
            if warned {
                Label(L10n.text("Content warning",
                    id: "component.masto.post.warning", language: words.language),systemImage:"exclamationmark.triangle")
                Text(verbatim:item.text("warning"))
            }
            if !warned || session.operation == "detail" { Text(verbatim:item.text("body")).desktopContentFont() }
            if let links = session.links, let target = links.destination(column:"link",item:item,index:index) {
                ServiceLinkButton(context:links,target:target)
            } else { Text(verbatim:item.text("link")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary()) }
            if ["home","bookmarks"].contains(session.operation) {
                if session.access.allowed.contains("detail") {
                    Button(warned
                        ? L10n.text("Reveal content and open details", id: "component.masto.post.reveal", language: words.language)
                        : L10n.text("Open details", id: "component.masto.post.details", language: words.language)) {
                        session.detail(item)
                    }.accessibilityIdentifier("mastodon-detail")
                } else { Text(L10n.text("Enable timeline access for details.",
                    id: "component.masto.post.enableDetails", language: words.language)) }
            } else if session.operation == "detail" {
                let saved = item.flag("bookmarked")
                let name = saved ? "unbookmark" : "bookmark"
                if session.access.allowed.contains(name) {
                    Button(saved
                        ? L10n.text("Review removal…", id: "component.masto.post.reviewRemoval", language: words.language)
                        : L10n.text("Review private bookmark…",
                                    id: "component.masto.post.reviewBookmark", language: words.language)) {
                        session.changeBookmark(item)
                    }.disabled(session.unknown).accessibilityIdentifier("mastodon-" + name)
                } else { Text(L10n.text("Enable bookmark changes for this account to edit.",
                    id: "component.masto.post.enableBookmark", language: words.language)) }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }
}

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
                Text(words("Filter the loaded page","筛选已加载的一页")).desktopUIFont(.headline)
                TextField(words("Author","作者"),text:$author).desktopInput()
                TextField(words("Visible text","可见正文"),text:$query).desktopInput()
                if author.utf8.count > 320 || query.utf8.count > 512 {
                    Text(words("Use up to 320 bytes for the author and 512 for text.", "作者最多 320 字节，正文筛选词最多 512 字节。"))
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
            Text(words("To browse, enable Home or Bookmarks for this account in Area settings.",
                       "如需浏览，请在领域设置中为此账号启用首页动态或收藏。")).foregroundStyle(DesktopSecondary())
        }
    }

    @ViewBuilder private var actions: some View {
        ForEach(["home","bookmarks"],id:\.self) { name in
            if session.access.allowed.contains(name) {
                Button(name == "home" ? words("Home timeline","首页动态") : words("My bookmarks","我的收藏")) {
                    session.list(name,author:author,query:query)
                }
                .disabled(author.utf8.count > 320 || query.utf8.count > 512)
                .accessibilityIdentifier("mastodon-" + name)
            }
        }
        if !author.isEmpty || !query.isEmpty {
            Button(words("Clear filters","清空筛选")) { author = ""; query = "" }
        }
    }

    private var pagination: some View {
        let number = session.pageNumber
        let name = session.operation == "home" ? words("Home","首页动态") : words("Bookmarks","收藏")
        let changed = session.filters != ["author":author,"query":query]
        return VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(verbatim: name).desktopUIFont(.headline)
                Text(words("Page \(number)", "第 \(number) 页")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            if changed {
                Text(words("Filters changed. Reload Home or Bookmarks to apply.","筛选条件已变更，请重新读取首页动态或收藏。"))
            } else {
                HStack {
                    if number > 1 {
                        Button(words("Previous","上一页")) { session.list(session.operation,author:author,query:query,page:number-1) }
                    }
                    if number < 10, session.result?.text("next") == String(number+1) {
                        Button(words("Next","下一页")) { session.list(session.operation,author:author,query:query,page:number+1) }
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
                Text(verbatim: words("Post #", "帖文 #") + item.fieldID)
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).textSelection(.enabled)
            }
            if item.flag("bookmarked") { Label(words("Bookmarked","已收藏"),systemImage:"bookmark.fill") }
            if warned {
                Label(words("Content warning","内容警告"),systemImage:"exclamationmark.triangle")
                Text(verbatim:item.text("warning"))
            }
            if !warned || session.operation == "detail" { Text(verbatim:item.text("body")).desktopContentFont() }
            if let links = session.links, let target = links.destination(column:"link",item:item,index:index) {
                ServiceLinkButton(context:links,target:target)
            } else { Text(verbatim:item.text("link")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary()) }
            if ["home","bookmarks"].contains(session.operation) {
                if session.access.allowed.contains("detail") {
                    Button(warned ? words("Reveal content and open details","显示正文并打开详情") : words("Open details","打开详情")) {
                        session.detail(item)
                    }.accessibilityIdentifier("mastodon-detail")
                } else { Text(words("Enable timeline access for details.","请启用时间线读取权限查看详情。")) }
            } else if session.operation == "detail" {
                let saved = item.flag("bookmarked")
                let name = saved ? "unbookmark" : "bookmark"
                if session.access.allowed.contains(name) {
                    Button(saved ? words("Review removal…","确认取消收藏…") : words("Review private bookmark…","确认加入私人收藏…")) {
                        session.changeBookmark(item)
                    }.disabled(session.unknown).accessibilityIdentifier("mastodon-" + name)
                } else { Text(words("Enable bookmark changes for this account to edit.","请为此账号启用收藏写入权限。")) }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }
}

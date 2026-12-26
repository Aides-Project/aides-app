import AidesCore
import SwiftUI

/// The page controls explicit reads. This native panel owns all local
/// writing and the one-use result, including the final approval handoff.
struct ConfluencePanel: View {
    let access: ConfluenceAccess
    let selection: ConfluenceSelection?
    let chinese: Bool
    @Binding var book: ConfluenceNotebook
    let perform: (ConfluenceRequest) -> Void
    let dismiss: () -> Void
    @ViewState private var selected = ""
    @ViewState private var composing = false

    private func l(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var draft: ConfluenceDraft { book.draft }
    private var mode: String { book.mode }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Label("Confluence",systemImage:"doc.on.doc").desktopUIFont(.headline)
            Text(verbatim:access.label)
            Text(verbatim:access.resource).desktopUIFont(.callout).foregroundStyle(.secondary)
            if let selection {
                metadata(selection)
                if let deadline = selection.deadline, let item = selection.rows.first {
                    preview(selection,item)
                        .task(id:selection.input.text("_selection")) {
                            do { try await Task.sleep(for:.seconds(max(0,deadline.timeIntervalSinceNow))) } catch { return }
                            if !Task.isCancelled { dismiss() }
                        }
                } else {
                    navigation(selection)
                }
            }
            if selection?.deadline == nil {
                DisclosureGroup(l("Local writing and remote changes","本地撰写与远端变更"),isExpanded:$composing) {
                    editor.padding(.top,8)
                }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .privacySensitive()
        .onChange(of:selection?.input.text("_selection")) { selected = "" }
    }

    /// Show the instant the host checked the source, including local offset
    /// so the repeated hour at the end of daylight saving stays unambiguous.
    nonisolated static func checkedAt(_ raw: String, chinese: Bool, zone: TimeZone = .autoupdatingCurrent) -> String {
        guard !raw.isEmpty else { return "" }
        let fractional = raw.contains(".")
        guard let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds:fractional).parse(raw) else { return "—" }
        let locale = Locale(identifier:chinese ? "zh-Hans" : "en")
        let style = Date.FormatStyle(date:.abbreviated,time:.standard,locale:locale,timeZone:zone)
            .timeZone(.iso8601(.long))
        return date.formatted(fractional ? style.secondFraction(.fractional(3)) : style)
    }

    @ViewBuilder private func metadata(_ response: ConfluenceSelection) -> some View {
        let result = response.result
        if !result.text("site").isEmpty {
            Text(verbatim:result.text("site") + " · " + result.text("space") + " · " +
                l("Root ","根页面 ") + result.text("root"))
        }
        let notice = switch result.text("status") {
        case "empty": l("No matches","没有匹配项")
        case "partial": l("Partial results. Narrow your search if there are no more pages.","结果不完整。如已无更多页，请缩小检索范围。")
        case "offline": l("Offline. Reconnect and read again.","当前离线。请重新连接后再读取。")
        case "rateLimited": l("Rate limited. Retry after ","已限流，请等待 ") +
            (result["retryAfter"]?.printable ?? "—") + l(" seconds."," 秒后重试。")
        default: l("Checked","核对时间")
        }
        let checked = Self.checkedAt(result.text("asOf"),chinese:chinese)
        Text(verbatim:[notice,checked].filter { !$0.isEmpty }.joined(separator:" · "))
            .desktopUIFont(.callout).foregroundStyle(.secondary)
        if ConfluenceAccess.writes.contains(response.operation) {
            if response.verified {
                Label(response.operation == "save" ? l("Draft verified. Unpublished.","远端草稿已回读，尚未发布。") :
                    l("Published version verified","已回读发布版本"),systemImage:"checkmark.circle")
            } else {
                Text(l("Readback mismatch. Check Confluence before another review.",
                       "回读结果不一致。再次预览前请在 Confluence 核对。")).foregroundStyle(DesktopWarning())
            }
        }
    }

    @ViewBuilder private func navigation(_ response: ConfluenceSelection) -> some View {
        if ConfluenceAccess.lists.contains(response.operation) && ["ok","partial","empty"].contains(response.result.text("status")) {
            HStack {
                if let back = response.turn(response.page - 1) {
                    Button(l("Previous","上一页")) { perform(back) }
                }
                Text(verbatim:l("Page ","第 ") + String(response.page) + l(""," 页"))
                if let next = response.turn(response.page + 1) {
                    Button(l("Next","下一页")) { perform(next) }
                }
            }
        }
        if !response.rows.isEmpty {
            Picker(l("Choose page","选择页面"),selection:$selected) {
                Text(l("Choose…","请选择…")).tag("")
                ForEach(response.rows.indices,id:\.self) { index in
                    let row = response.rows[index]
                    Text(verbatim:row.text("title") + " · " + row.fieldID).tag(row.fieldID)
                }
            }
            .accessibilityIdentifier("confluence-page")
            if let read = response.open(selected) {
                if access.allowed.contains(read.operation) {
                    Button(l("Read latest","读取最新内容")) { perform(read) }
                }
                if let children = response.open(selected,children:true), access.allowed.contains("tree") {
                    Button(l("Browse children","浏览子页面")) { perform(children) }
                }
                Button(l("Use as target","设为目标")) {
                    book.target = selected
                    book.mode = read.operation == "draft" ? "publish" : "save"
                    composing = true
                }
            }
        }
    }

    private var editor: some View {
        VStack(alignment:.leading,spacing:8) {
            Text(l("Local text stays in this page session. Keep a separate copy before leaving or changing roots.",
                   "本地文字仅在本次页面会话中保留。离开或更换根页面前请另存自己的文字。"))
                .desktopUIFont(.callout).foregroundStyle(.secondary)
            Picker(l("Change","变更方式"),selection:$book.mode) {
                Text(l("New child draft","新建子页面草稿")).tag("save")
                Text(l("Publish a draft","发布远端草稿")).tag("publish")
                Text(l("Append to a page","向页面追加段落")).tag("update")
            }
            let target = mode == "save" ? l("Parent page ID","父页面 ID") :
                mode == "publish" ? l("Remote draft ID","远端草稿 ID") : l("Page ID","页面 ID")
            TextField(target,text:$book.target).textFieldStyle(.roundedBorder).accessibilityLabel(target)
            if let review = ConfluenceRequest.preview(resource:access.resource,id:book.target,mode:mode) {
                if mode != "publish" {
                    if mode == "save" {
                        TextField(l("New title","新标题"),text:$book.draft.title).textFieldStyle(.roundedBorder)
                    }
                    let label = l("Your new paragraphs","你撰写的新段落")
                    Text(label)
                    TextEditor(text:$book.draft.body).frame(height:116)
                        .overlay(RoundedRectangle(cornerRadius:6).stroke(.secondary.opacity(0.4)))
                        .accessibilityLabel(label)
                    Text(verbatim:String(draft.body.utf8.count) + l(" / 8192 bytes · 200 lines maximum"," / 8192 字节 · 最多 200 行"))
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                } else {
                    Text(l("Only your own never-published draft can be published, exactly as reviewed.",
                           "仅能原样发布自己从未发布过的远端草稿。"))
                }
                if access.allowed.contains(mode) && access.allowed.contains("review") {
                    Button(reviewTitle) { perform(review) }.disabled(!draft.ready(mode))
                        .accessibilityIdentifier("confluence-review-" + mode)
                } else {
                    Text(l("To request this change, enable review and this action for the account and area.",
                           "如要提交变更，请在此账号和领域启用预览及对应操作。"))
                }
            }
        }
    }

    private var reviewTitle: String {
        switch mode {
        case "save": l("Review new draft","预览新草稿")
        case "publish": l("Review publication","预览发布")
        default: l("Review changes","预览更新")
        }
    }

    private var submitTitle: String {
        switch mode {
        case "save": l("Save remote draft","保存远端草稿")
        case "publish": l("Publish unchanged","原样发布")
        default: l("Append paragraphs","追加段落")
        }
    }

    @ViewBuilder private func preview(_ response: ConfluenceSelection, _ item: ComponentJSON) -> some View {
        let visibility = item.text("visibility").components(separatedBy:" · ")
        Text(reviewTitle).desktopUIFont(.headline)
        Text(verbatim:item.text("title") + " · " + item.fieldID + " · v" + item.text("version"))
        Text(verbatim:l("Space and parent","空间与父页面") + " · " + visibility[1] + " · " +
             (visibility[2].isEmpty ? l("No parent","无父页面") : visibility[2]))
        Text(visibility[0] == "restricted" ?
            l("Page or ancestor restrictions apply.","受页面或上级页面阅读权限限制。") :
            l("Space permissions apply.","受空间权限限制。"))
        if mode == "save" {
            Text(l("This creates an unpublished child draft. Publication requires a separate review.",
                   "仅新建未发布的子页面草稿。发布时需另行预览审批。"))
            Text(verbatim:draft.title).desktopUIFont(.headline)
        } else {
            Text(mode == "publish" ? l("Remote draft → published page, unchanged","远端草稿 → 原样发布") :
                 l("Current text, kept unchanged","保留以下现有正文"))
            Text(verbatim:item.text("body")).textSelection(.enabled)
            Text(l("Publishing or updating may notify watchers. Concurrent edits can still occur after review.",
                   "发布或更新可能通知关注者。预览后仍有并发编辑的风险。")).foregroundStyle(DesktopWarning())
        }
        if mode != "publish" {
            Text(l("New paragraphs","新增段落")).desktopUIFont(.headline)
            Text(verbatim:draft.body).textSelection(.enabled)
        }
        Text(l("One use within ten minutes. If interrupted, verify in Confluence before reviewing again.",
               "预览十分钟内单次有效。中断后请先在 Confluence 核对，再重新预览。")).desktopUIFont(.callout)
        if response.mode == mode, item.fieldID == book.target, access.allowed.contains(mode),
           let write = response.write(draft) {
            Button(submitTitle) { perform(write) }.accessibilityIdentifier("confluence-" + mode)
        } else {
            Text(l("Recheck the target and content limits, then review again.","请核对目标和内容限制后重新预览。"))
        }
        Button(l("Back to local writing","返回本地撰写")) { dismiss() }
    }
}

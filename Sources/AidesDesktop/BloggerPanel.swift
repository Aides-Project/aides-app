import AidesCore
import SwiftUI

struct BloggerPanel: View {
    let access: BloggerAccess
    let form: ComponentActionForm
    @Binding var editor: BloggerEditor
    let chinese: Bool
    let select: (ComponentJSON) -> Void
    let perform: (String) -> Void
    @ViewState private var deleting = false

    private var target: BloggerEditor.Target? { BloggerEditor.Target(form.fields) }
    private func text(_ en: String, _ zh: String) -> String { chinese ? zh : en }
    private var newDraft: String { text("New local draft","新建本地草稿") }
    private var discard: String { text("Discard local draft","丢弃本地草稿") }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(verbatim:access.account).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if let queue = editor.queue, queue["resource"] == form.fields["resource"],
               access.allowed.contains("queue") {
                let lower = queue.text("status") == "partial" ? " ≥ " : " "
                LabeledContent(text("Drafts","草稿"), value: lower + (queue["drafts"]?.printable ?? ""))
                LabeledContent(text("Scheduled","定时"), value: lower + (queue["scheduled"]?.printable ?? ""))
                ServiceFacts(["Blogger #" + queue.text("resource"), queue.text("asOf")])
                if queue.text("status") == "partial" {
                    Text(text("Partial count. More posts may be available.","仅为部分统计，实际篇数可能更多。"))
                }
            }
            choices
            if let current = editor.target, current != target {
                Text(text("This draft belongs to a different blog or post.", "本地草稿属于另一个博客或文章。"))
                ServiceFacts([text("Blog #","博客 #") + current.blog, current.post.isEmpty ? newDraft : text("Post #","文章 #") + current.post])
                Button(text("Return to draft", "返回原草稿")) { select(current.fields) }
                    .disabled(!access.blogs.contains(current.blog))
            } else if let target, access.allowed.contains("compare") {
                if editor.target != nil {
                    compose(target)
                } else if target.post.isEmpty {
                    Button(newDraft) { editor.start(target) }
                } else if let result = form.result, form.actionID == "detail",
                          result.text("resource") == target.blog, result.items("items").count == 1,
                          let row = result.items("items").first, row.fieldID == target.post {
                    if row.flag("editable"), row.text("state") == "DRAFT", row["author"] == result["author"],
                       ["ADMIN","AUTHOR"].contains(result.text("role")), row["body"]?.stringValue != nil {
                        Button(text("Edit a local copy","编辑本地副本")) { editor.start(target,row:row) }
                    } else {
                        Text(text("Read only. Only your plain-text drafts can be edited here.",
                                  "只读。这里只能编辑本人的纯文本草稿。")).foregroundStyle(DesktopSecondary())
                    }
                } else {
                    Text(text("Open post details below to edit your saved draft.",
                              "打开下方的文章详情，编辑已保存的草稿。")).foregroundStyle(DesktopSecondary())
                }
                if editor.target == nil && !target.post.isEmpty {
                    Button(newDraft) { select(target.fields.updating("id",.string(""))) }
                }
            } else {
                Text(text("Choose a permitted blog ID below. To edit, enable Compare and the write operations you need.",
                          "请在下方选择已授权的博客 ID。编辑需开启比较及所需的写入操作。")).foregroundStyle(DesktopSecondary())
            }
            if let draft = editor.target {
                Button(discard,role:.destructive) { deleting = true }
                    .confirmationDialog(discard, isPresented:$deleting, titleVisibility:.visible) {
                        Button(discard,role:.destructive) { editor = BloggerEditor() }
                        Button(text("Keep editing","继续编辑"),role:.cancel) {}
                    } message: {
                        Text(verbatim: [editor.draft.title, text("Blog #","博客 #") + draft.blog,
                            text("Only this local copy will be lost. Blogger will not change.", "只会丢弃本地副本，Blogger 上的内容不受影响。")]
                            .filter { !$0.isEmpty }.joined(separator:"\n"))
                    }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .buttonStyle(.desktopFlat)
        .privacySensitive()
        .preference(key: SettingsDraftKey.self, value: editor.hasEdits)
        .task(id:editor.review?.deadline) {
            guard let deadline = editor.review?.deadline else { return }
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            editor.expire(at:deadline)
        }
    }

    /// Keep the exact route out of the label unless two visible rows would
    /// otherwise be indistinguishable. Selection always uses the service ID.
    private func options(_ rows: [ComponentJSON], blogs: Bool) -> [DesktopOption<String>] {
        let field = blogs ? "domain" : "state"
        let duplicateTitles = Dictionary(grouping: rows) { $0.text("title").lowercased() }
        return rows.map { row in
            let id = blogs ? row.text("resource") : row.fieldID
            let title = row.text("title")
            let peers = duplicateTitles[title.lowercased()] ?? []
            let duplicate = peers.filter { $0.text(field) == row.text(field) }.count > 1
            let name = title.isEmpty ? "#" + id : duplicate ? title + " (#" + id + ")" : title
            return DesktopOption(id, name, detail: row.text(field))
        }
    }

    @ViewBuilder private var choices: some View {
        if let output = form.result, output.text("source") == "blogger", form.fields == form.submittedFields,
           let action = form.actionID, access.allowed.contains(action) {
            if action == "blogs" {
                let rows = output.items("items").filter { access.blogs.contains($0.text("resource")) }
                if !rows.isEmpty {
                    DesktopPicker(text("Choose an authorized blog","选择已授权的博客"), selection: Binding(
                        get: { form.fields.text("resource") },
                        set: { select(.object(["resource": .string($0), "id": .string("")])) }),
                        options: options(rows, blogs: true), showsLabel: false)
                }
            } else if action == "posts", output["resource"] == form.fields["resource"] {
                if output.text("status") == "partial" {
                    Text(text("Page limit reached. Use a label to narrow the results.",
                              "已达到分页上限，请按标签缩小范围。")).foregroundStyle(DesktopWarning())
                } else if let next = output["next"]?.stringValue, !next.isEmpty {
                    DisclosureGroup(text("Next page code","下一页代码")) {
                        Text(verbatim: next).textSelection(.enabled)
                    }
                }
                let rows = output.items("items").filter { BloggerAccess.valid($0.fieldID) }
                if !rows.isEmpty {
                    DesktopPicker(text("Choose a post for details","选择文章以查看详情"), selection: Binding(
                        get: { form.fields.fieldID },
                        set: { select(form.fields.updating("id", .string($0))) }),
                        options: options(rows, blogs: false), showsLabel: false)
                }
            }
        }
    }

    @ViewBuilder private func compose(_ target: BloggerEditor.Target) -> some View {
        Text(text("Local draft","本地草稿")).desktopUIFont(.headline)
        ServiceFacts([text("Blog #","博客 #") + target.blog, target.post.isEmpty ? "" : text("Post #","文章 #") + target.post])
        Text(text("In memory only. Leaving this page or losing access clears this copy.",
                  "本地副本仅在内存中保留，离开页面或失去授权时清除。")).foregroundStyle(DesktopSecondary())
        if let receipt = editor.receipt {
            Label(text("Verified in Blogger","已在 Blogger 回读核实"), systemImage:"checkmark.circle")
            Text(verbatim: receipt.text("state"))
            ServiceFacts([text("Updated","更新于"), receipt.text("updated")])
            if !receipt.text("published").isEmpty {
                ServiceFacts([receipt.text("state") == "SCHEDULED" ? text("Scheduled for","计划发布于") : text("Published","发布于"),
                              receipt.text("published")])
            }
            DisclosureGroup(text("Post details","文章详情")) {
                ServiceFacts(["#" + receipt.fieldID,receipt.text("link")]).textSelection(.enabled)
            }
        }
        TextField(text("Title","标题"),text:$editor.draft.title).desktopInput()
        Text(text("Plain text","纯文本")).desktopUIFont(.callout)
        TextEditor(text:$editor.draft.body)
            .frame(minHeight:100,idealHeight:140,maxHeight:220)
            .desktopInput(.multiline)
            .accessibilityLabel(text("Post body","文章正文"))
        TextField(text("Labels, separated by commas","标签，用英文逗号分隔"),text:$editor.draft.labels).desktopInput()
        ServiceFacts([text("Title","标题") + " \(editor.draft.title.utf8.count)/150 B",
                      text("Text","正文") + " \(editor.draft.body.utf8.count)/8192 B",
                      text("Labels","标签") + " \(editor.draft.labels.utf8.count)/200 B"])
        if !editor.draft.empty && !editor.draft.valid {
            Text(text("Check byte limits, nonempty text, title spacing and up to 20 distinct labels. Avoid angle brackets in titles and labels.",
                      "请核对字节上限，标题和正文不能为空，标题两端不能有空格，标签不重复且最多 20 个。标题和标签不能含尖括号。"))
                .foregroundStyle(DesktopWarning())
        }
        if !target.post.isEmpty { timing }
        Button(text("Compare and preview","比较并预览")) { perform("compare") }
            .buttonStyle(.desktopFlatProminent)
            .disabled(!editor.draft.valid)
            .accessibilityIdentifier("blogger-compare")
        if editor.expired {
            Text(text("Preview expired. Compare again.","预览已过期，请重新比较。")).foregroundStyle(DesktopWarning())
        }
        if let review = editor.review, let action = editor.action { preview(review,action:action,target:target) }
    }

    @ViewBuilder private var timing: some View {
        DisclosureGroup(text("Publishing time for a matching saved draft","已保存且一致的草稿发布时间")) {
            VStack(alignment:.leading,spacing:8) {
                TextField(text("Time zone, e.g. Asia/Shanghai","时区，例如 Asia/Shanghai"),text:$editor.zone).desktopInput()
                Toggle(text("Schedule instead of publishing immediately","定时发布"),isOn:$editor.scheduled).toggleStyle(.switch)
                if editor.scheduled, let zone = TimeZone(identifier:editor.zone) {
                    DatePicker(text("Publish at","发布于"),selection:$editor.date)
                        .environment(\.timeZone,zone)
                    Text(verbatim:editor.timestamp ?? "—")
                }
                Text(text("Changing time or zone requires another preview. Allow at least two minutes after approval.",
                          "更改时间或时区后需重新预览。请为审批后预留至少两分钟。"))
                    .foregroundStyle(DesktopSecondary())
            }
        }
    }

    @ViewBuilder private func preview(_ review: BloggerEditor.Review, action: String,
                                      target: BloggerEditor.Target) -> some View {
        let title = switch action {
        case "create": text("Save to Blogger drafts","保存为站内草稿")
        case "edit": text("Replace saved draft","替换站内草稿")
        case "publish": text("Publish now","立即发布")
        default: text("Schedule publication","定时发布")
        }
        Divider()
        Text(title).desktopUIFont(.headline)
        Text(verbatim: review.domain)
        ServiceFacts([text("Blog #","博客 #") + target.blog, text("Author","作者") + " #\(review.author)"])
        if let remote = review.remote {
            ServiceFacts(["#" + remote.fieldID, remote.text("state"), remote.text("updated")])
            if review.save != nil {
                Text(text("Saved version","站内版本")).desktopUIFont(.headline)
                Text(verbatim:[remote.text("title"),remote.text("body"),remote.text("labels")].joined(separator:"\n\n"))
            }
        }
        Text(review.save == nil ? text("Matches the saved draft","与站内草稿一致") : text("Local version","本地版本"))
            .desktopUIFont(.headline)
        Text(verbatim:editor.draft.preview)
        if review.save == nil {
            ServiceFacts([editor.zone, editor.scheduled ? editor.timestamp ?? "—" : text("Now","立即")])
            Text(text("Anyone may read this post. Check the blog’s reader settings in Blogger first.",
                      "任何人都可能阅读这篇文章。请先在 Blogger 中核对博客的读者设置。")).foregroundStyle(DesktopWarning())
            if editor.timestamp == nil || (editor.scheduled && editor.date.timeIntervalSinceNow < 121) {
                Text(text("Enter a valid time zone and allow time for approval.","请填写有效时区并预留审批时间。"))
                    .foregroundStyle(DesktopWarning())
            }
        } else {
            Text(text("Blog editors may see this draft. Compare again before publishing.",
                      "博客编辑者可能看到草稿。发布前需重新比较。"))
        }
        if access.allowed.contains(action) {
            Toggle(review.save == nil
                   ? text("I verified author, blog, possible public access, time and time zone.",
                          "我已核实作者、博客、可能公开的读者范围、时间和时区。")
                   : text("I verified the author, blog and draft to save.","我已核实作者、博客和要保存的草稿。"),
                   isOn:$editor.confirmed).toggleStyle(.checkbox)
            Button(text("Request approval for “\(title)”","申请审批“\(title)”")) { perform(action) }
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("blogger-" + action)
                .disabled(!editor.confirmed || (review.save == nil &&
                    (editor.timestamp == nil || (editor.scheduled && editor.date.timeIntervalSinceNow < 121))))
            Text(text("One use within five minutes. If delivery is unclear, check Blogger before any new request.",
                      "五分钟内仅可使用一次。结果不明时，请先在 Blogger 核实再发起新请求。")).foregroundStyle(DesktopSecondary())
        } else {
            Text(text("Enable this write in the Blogger connection and area settings.",
                      "请在 Blogger 连接与领域设置中启用此写入操作。")).foregroundStyle(DesktopSecondary())
        }
    }
}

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
            Text(verbatim:access.account).desktopUIFont(.callout).foregroundStyle(.secondary)
            if let queue = editor.queue, queue["resource"] == form.fields["resource"],
               access.allowed.contains("queue") {
                let lower = queue.text("status") == "partial" ? " ≥ " : " "
                Text(verbatim: text("Drafts","草稿") + lower + (queue["drafts"]?.printable ?? "") +
                     " · " + text("Scheduled","定时") + lower + (queue["scheduled"]?.printable ?? ""))
                    .desktopUIFont(.headline)
                Text(verbatim:"Blogger · #" + queue.text("resource") + " · " + queue.text("asOf"))
                if queue.text("status") == "partial" {
                    Text(text("Partial count. More posts may be available.","仅为部分统计，实际篇数可能更多。"))
                }
            }
            choices
            if let current = editor.target, current != target {
                Text(text("Your draft is still attached to blog and post", "本地草稿仍绑定以下博客与文章") +
                     " · " + current.blog + " / " + (current.post.isEmpty ? newDraft : current.post))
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
                                  "只读。这里只能编辑本人的纯文本草稿。")).foregroundStyle(.secondary)
                    }
                } else {
                    Text(text("Open post details below to edit your saved draft.",
                              "打开下方的文章详情，编辑已保存的草稿。")).foregroundStyle(.secondary)
                }
                if editor.target == nil && !target.post.isEmpty {
                    Button(newDraft) { select(target.fields.updating("id",.string(""))) }
                }
            } else {
                Text(text("Choose a permitted blog ID below. To edit, enable Compare and the write operations you need.",
                          "请在下方选择已授权的博客 ID。编辑需开启比较及所需的写入操作。")).foregroundStyle(.secondary)
            }
            if editor.target != nil {
                Button(discard,role:.destructive) { deleting = true }
                    .confirmationDialog(discard,isPresented:$deleting) {
                        Button(discard,role:.destructive) { editor = BloggerEditor() }
                        Button(text("Cancel","取消"),role:.cancel) {}
                    }
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .fixedSize(horizontal:false,vertical:true)
        .privacySensitive()
        .task(id:editor.review?.deadline) {
            guard let deadline = editor.review?.deadline else { return }
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            editor.expire(at:deadline)
        }
    }

    @ViewBuilder private var choices: some View {
        if let output = form.result, output.text("source") == "blogger", form.fields == form.submittedFields,
           let action = form.actionID, access.allowed.contains(action) {
            if action == "blogs" {
                let rows = output.items("items").filter { access.blogs.contains($0.text("resource")) }
                if !rows.isEmpty {
                    Menu(text("Choose an authorized blog","选择已授权的博客")) {
                        ForEach(rows.indices,id:\.self) { index in
                            let row = rows[index]
                            Button {
                                select(.object(["resource":.string(row.text("resource")),"id":.string("")]))
                            } label: {
                                Text(verbatim:[row.text("title"),row.text("domain"),row.text("resource")].joined(separator:" · "))
                            }
                        }
                    }
                }
            } else if action == "posts", output["resource"] == form.fields["resource"] {
                if output.text("status") == "partial" {
                    Text(text("Page limit reached. Use a label to narrow the results.",
                              "已达到分页上限，请按标签缩小范围。")).foregroundStyle(DesktopWarning())
                } else if let next = output["next"]?.stringValue {
                    Text(text("Next page","下一页") + " · " + next)
                }
                let rows = output.items("items").filter { BloggerAccess.valid($0.fieldID) }
                if !rows.isEmpty {
                    Menu(text("Choose a post for details","选择文章以查看详情")) {
                        ForEach(rows.indices,id:\.self) { index in
                            let row = rows[index]
                            Button {
                                select(form.fields.updating("id",row["id"]))
                            } label: {
                                Text(verbatim:[row.text("title"),row.text("state"),row.fieldID].joined(separator:" · "))
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func compose(_ target: BloggerEditor.Target) -> some View {
        Text(text("Local draft","本地草稿") + " · " + target.blog + (target.post.isEmpty ? "" : " / " + target.post))
            .desktopUIFont(.headline)
        Text(text("In memory only. Leaving this page or losing access clears this copy.",
                  "本地副本仅在内存中保留，离开页面或失去授权时清除。")).foregroundStyle(.secondary)
        if let receipt = editor.receipt {
            Label(text("Verified in Blogger","已在 Blogger 回读核实") + " · " + receipt.text("state"),
                  systemImage:"checkmark.circle")
            Text(verbatim: [receipt.fieldID,receipt.text("updated"),receipt.text("published"),receipt.text("link")]
                .filter { !$0.isEmpty }.joined(separator:" · "))
        }
        TextField(text("Title","标题"),text:$editor.draft.title)
        Text(text("Plain text","纯文本")).desktopUIFont(.callout)
        TextEditor(text:$editor.draft.body)
            .frame(minHeight:100,idealHeight:140,maxHeight:220)
            .overlay(RoundedRectangle(cornerRadius:5).stroke(.secondary.opacity(0.4)))
            .accessibilityLabel(text("Post body","文章正文"))
        TextField(text("Labels, separated by commas","标签，用英文逗号分隔"),text:$editor.draft.labels)
        let sizes = "\(editor.draft.title.utf8.count)/150 · \(editor.draft.body.utf8.count)/8192 · \(editor.draft.labels.utf8.count)/200"
        Text(text("Title, text, labels in bytes","标题、正文、标签字节数") + " · " + sizes)
            .desktopUIFont(.callout).foregroundStyle(.secondary)
        if !editor.draft.empty && !editor.draft.valid {
            Text(text("Check byte limits, nonempty text, title spacing and up to 20 distinct labels. Avoid angle brackets in titles and labels.",
                      "请核对字节上限，标题和正文不能为空，标题两端不能有空格，标签不重复且最多 20 个。标题和标签不能含尖括号。"))
                .foregroundStyle(DesktopWarning())
        }
        if !target.post.isEmpty { timing }
        Button(text("Compare and preview","比较并预览")) { perform("compare") }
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
                TextField(text("Time zone, e.g. Asia/Shanghai","时区，例如 Asia/Shanghai"),text:$editor.zone)
                Toggle(text("Schedule instead of publishing immediately","定时发布"),isOn:$editor.scheduled)
                if editor.scheduled, let zone = TimeZone(identifier:editor.zone) {
                    DatePicker(text("Publish at","发布于"),selection:$editor.date)
                        .environment(\.timeZone,zone)
                    Text(verbatim:editor.timestamp ?? "—")
                }
                Text(text("Changing time or zone requires another preview. Allow at least two minutes after approval.",
                          "更改时间或时区后需重新预览。请为审批后预留至少两分钟。"))
                    .foregroundStyle(.secondary)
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
        Text(verbatim:"\(review.domain) · #\(target.blog) · " + text("Author","作者") + " #\(review.author)")
        if let remote = review.remote {
            Text(verbatim:[remote.fieldID,remote.text("state"),remote.text("updated")].joined(separator:" · "))
            if review.save != nil {
                Text(text("Saved version","站内版本")).desktopUIFont(.headline)
                Text(verbatim:[remote.text("title"),remote.text("body"),remote.text("labels")].joined(separator:"\n\n"))
            }
        }
        Text(review.save == nil ? text("Matches the saved draft","与站内草稿一致") : text("Local version","本地版本"))
            .desktopUIFont(.headline)
        Text(verbatim:editor.draft.preview)
        if review.save == nil {
            Text(verbatim:editor.zone + " · " + (editor.scheduled ? editor.timestamp ?? "—" : text("Now","立即")))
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
                   isOn:$editor.confirmed)
            Button(text("Request approval","请求审批") + " · " + title) { perform(action) }
                .accessibilityIdentifier("blogger-" + action)
                .disabled(!editor.confirmed || (review.save == nil &&
                    (editor.timestamp == nil || (editor.scheduled && editor.date.timeIntervalSinceNow < 121))))
            Text(text("One use within five minutes. If delivery is unclear, check Blogger before any new request.",
                      "五分钟内仅可使用一次。结果不明时，请先在 Blogger 核实再发起新请求。")).foregroundStyle(.secondary)
        } else {
            Text(text("Enable this write in the Blogger connection and area settings.",
                      "请在 Blogger 连接与领域设置中启用此写入操作。")).foregroundStyle(.secondary)
        }
    }
}

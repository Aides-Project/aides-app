import AidesCore
import SwiftUI

struct BloggerPanel: View {
    let access: BloggerAccess
    let form: ComponentActionForm
    @Binding var editor: BloggerEditor
    let language: AppLanguage
    let select: (ComponentJSON) -> Void
    let perform: (String) -> Void
    @ViewState private var deleting = false

    private var target: BloggerEditor.Target? { BloggerEditor.Target(form.fields) }
    private var newDraft: String { L10n.text("New local draft", language: language) }
    private var discard: String { L10n.text("Discard local draft", language: language) }

    private func queueCount(_ value: ComponentJSON?) -> String {
        value?.intValue?.formatted(.number.locale(language.resolved.locale)) ?? value?.printable ?? ""
    }

    private func blogID(_ id: String) -> String {
        L10n.text("Blog #\(id)", id: "component.blogger.blogID", language: language)
    }

    private func postID(_ id: String) -> String {
        L10n.text("Post #\(id)", id: "component.blogger.postID", language: language)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(verbatim:access.account).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if let queue = editor.queue, queue["resource"] == form.fields["resource"],
               access.allowed.contains("queue") {
                let lower = queue.text("status") == "partial" ? " ≥ " : " "
                LabeledContent(L10n.text("Drafts", id: "component.blogger.drafts", language: language),
                               value: lower + queueCount(queue["drafts"]))
                LabeledContent(L10n.text("Scheduled", id: "component.blogger.scheduled", language: language),
                               value: lower + queueCount(queue["scheduled"]))
                ServiceFacts(["Blogger #" + queue.text("resource"), queue.text("asOf")])
                if queue.text("status") == "partial" {
                    Text(L10n.text("Partial count. More posts may be available.", language: language))
                }
            }
            choices
            if let current = editor.target, current != target {
                Text(L10n.text("This draft belongs to a different blog or post.", language: language))
                ServiceFacts([blogID(current.blog), current.post.isEmpty ? newDraft : postID(current.post)])
                Button(L10n.text("Return to draft", language: language)) { select(current.fields) }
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
                        Button(L10n.text("Edit a local copy", language: language)) { editor.start(target,row:row) }
                    } else {
                        Text(L10n.text("Read only. Only your plain-text drafts can be edited here.", language: language))
                            .foregroundStyle(DesktopSecondary())
                    }
                } else {
                    Text(L10n.text("Open post details below to edit your saved draft.", language: language))
                        .foregroundStyle(DesktopSecondary())
                }
                if editor.target == nil && !target.post.isEmpty {
                    Button(newDraft) { select(target.fields.updating("id",.string(""))) }
                }
            } else {
                Text(L10n.text("Choose a permitted blog ID below. To edit, enable Compare and the write operations you need.", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
            if let draft = editor.target {
                Button(discard,role:.destructive) { deleting = true }
                    .confirmationDialog(discard, isPresented:$deleting, titleVisibility:.visible) {
                        Button(discard,role:.destructive) { editor = BloggerEditor() }
                        Button(L10n.text("Keep editing", id: "component.blogger.keepEditing", language: language),role:.cancel) {}
                    } message: {
                        Text(verbatim: [editor.draft.title, blogID(draft.blog),
                            L10n.text("Only this local copy will be lost. Blogger will not change.", language: language)]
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
                    DesktopPicker(L10n.text("Choose an authorized blog",
                        id: "component.blogger.chooseBlog", language: language), selection: Binding(
                        get: { form.fields.text("resource") },
                        set: { select(.object(["resource": .string($0), "id": .string("")])) }),
                        options: options(rows, blogs: true), showsLabel: false)
                }
            } else if action == "posts", output["resource"] == form.fields["resource"] {
                if output.text("status") == "partial" {
                    Text(L10n.text("Page limit reached. Use a label to narrow the results.", language: language))
                        .foregroundStyle(DesktopWarning())
                } else if let next = output["next"]?.stringValue, !next.isEmpty {
                    DisclosureGroup(L10n.text("Next page code", language: language)) {
                        Text(verbatim: next).textSelection(.enabled)
                    }
                }
                let rows = output.items("items").filter { BloggerAccess.valid($0.fieldID) }
                if !rows.isEmpty {
                    DesktopPicker(L10n.text("Choose a post for details", language: language), selection: Binding(
                        get: { form.fields.fieldID },
                        set: { select(form.fields.updating("id", .string($0))) }),
                        options: options(rows, blogs: false), showsLabel: false)
                }
            }
        }
    }

    @ViewBuilder private func compose(_ target: BloggerEditor.Target) -> some View {
        Text(L10n.text("Local draft", language: language)).desktopUIFont(.headline)
        ServiceFacts([blogID(target.blog), target.post.isEmpty ? "" : postID(target.post)])
        Text(L10n.text("In memory only. Leaving this page or losing access clears this copy.", language: language))
            .foregroundStyle(DesktopSecondary())
        if let receipt = editor.receipt {
            Label(L10n.text("Verified in Blogger", language: language), systemImage:"checkmark.circle")
            Text(verbatim: receipt.text("state"))
            ServiceFacts([L10n.text("Updated", id: "component.blogger.updated", language: language), receipt.text("updated")])
            if !receipt.text("published").isEmpty {
                ServiceFacts([receipt.text("state") == "SCHEDULED" ? L10n.text("Scheduled for", id: "component.blogger.scheduledFor", language: language)
                    : L10n.text("Published", id: "component.blogger.published", language: language),
                              receipt.text("published")])
            }
            DisclosureGroup(L10n.text("Post details", id: "component.blogger.postDetails", language: language)) {
                ServiceFacts(["#" + receipt.fieldID,receipt.text("link")]).textSelection(.enabled)
            }
        }
        TextField(L10n.text("Title", id: "component.blogger.title", language: language),text:$editor.draft.title).desktopInput()
        Text(L10n.text("Plain text", language: language)).desktopUIFont(.callout)
        TextEditor(text:$editor.draft.body)
            .frame(minHeight:100,idealHeight:140,maxHeight:220)
            .desktopInput(.multiline)
            .accessibilityLabel(L10n.text("Post body", language: language))
        TextField(L10n.text("Labels, separated by commas",
            id: "component.blogger.labels", language: language),text:$editor.draft.labels).desktopInput()
        let locale = language.resolved.locale
        ServiceFacts([L10n.text("Title \(editor.draft.title.utf8.count.formatted(.number.locale(locale)))/150 B",
            id: "component.blogger.titleBytes", language: language),
                      L10n.text("Text \(editor.draft.body.utf8.count.formatted(.number.locale(locale)))/8192 B",
                          id: "component.blogger.bodyBytes", language: language),
                      L10n.text("Labels \(editor.draft.labels.utf8.count.formatted(.number.locale(locale)))/200 B",
                          id: "component.blogger.labelsBytes", language: language)])
        if !editor.draft.empty && !editor.draft.valid {
            Text(L10n.text("Check byte limits, nonempty text, title spacing and up to 20 distinct labels. Avoid angle brackets in titles and labels.", language: language))
                .foregroundStyle(DesktopWarning())
        }
        if !target.post.isEmpty { timing }
        Button(L10n.text("Compare and preview", language: language)) { perform("compare") }
            .buttonStyle(.desktopFlatProminent)
            .disabled(!editor.draft.valid)
            .accessibilityIdentifier("blogger-compare")
        if editor.expired {
            Text(L10n.text("Preview expired. Compare again.", language: language)).foregroundStyle(DesktopWarning())
        }
        if let review = editor.review, let action = editor.action { preview(review,action:action,target:target) }
    }

    @ViewBuilder private var timing: some View {
        DisclosureGroup(L10n.text("Publishing time for a matching saved draft", language: language)) {
            VStack(alignment:.leading,spacing:8) {
                TextField(L10n.text("Time zone, e.g. Asia/Shanghai", language: language),text:$editor.zone).desktopInput()
                Toggle(L10n.text("Schedule instead of publishing immediately", language: language),isOn:$editor.scheduled).toggleStyle(.switch)
                if editor.scheduled, let zone = TimeZone(identifier:editor.zone) {
                    DatePicker(L10n.text("Publish at", language: language),selection:$editor.date)
                        .environment(\.timeZone,zone)
                        .environment(\.locale, language.resolved.locale)
                    Text(verbatim:editor.timestamp ?? "—")
                }
                Text(L10n.text("Changing time or zone requires another preview. Allow at least two minutes after approval.", language: language))
                    .foregroundStyle(DesktopSecondary())
            }
        }
    }

    @ViewBuilder private func preview(_ review: BloggerEditor.Review, action: String,
                                      target: BloggerEditor.Target) -> some View {
        let title = switch action {
        case "create": L10n.text("Save to Blogger drafts", language: language)
        case "edit": L10n.text("Replace saved draft", id: "component.blogger.replaceDraft", language: language)
        case "publish": L10n.text("Publish now", id: "component.blogger.publishNow", language: language)
        default: L10n.text("Schedule publication", id: "component.blogger.schedulePublication", language: language)
        }
        Divider()
        Text(title).desktopUIFont(.headline)
        Text(verbatim: review.domain)
        ServiceFacts([blogID(target.blog), L10n.text("Author #\(review.author)", id: "component.blogger.authorID", language: language)])
        if let remote = review.remote {
            ServiceFacts(["#" + remote.fieldID, remote.text("state"), remote.text("updated")])
            if review.save != nil {
                Text(L10n.text("Saved version", language: language)).desktopUIFont(.headline)
                Text(verbatim:[remote.text("title"),remote.text("body"),remote.text("labels")].joined(separator:"\n\n"))
            }
        }
        Text(review.save == nil ? L10n.text("Matches the saved draft", language: language)
            : L10n.text("Local version", language: language))
            .desktopUIFont(.headline)
        Text(verbatim:editor.draft.preview)
        if review.save == nil {
            ServiceFacts([editor.zone, editor.scheduled ? editor.timestamp ?? "—"
                : L10n.text("Now",
                id: "component.blogger.now", language: language)])
            Text(L10n.text("Anyone may read this post. Check the blog’s reader settings in Blogger first.", language: language))
                .foregroundStyle(DesktopWarning())
            if editor.timestamp == nil || (editor.scheduled && editor.date.timeIntervalSinceNow < 121) {
                Text(L10n.text("Enter a valid time zone and allow time for approval.", language: language))
                    .foregroundStyle(DesktopWarning())
            }
        } else {
            Text(L10n.text("Blog editors may see this draft. Compare again before publishing.", language: language))
        }
        if access.allowed.contains(action) {
            Toggle(review.save == nil
                   ? L10n.text("I verified author, blog, possible public access, time and time zone.", language: language)
                   : L10n.text("I verified the author, blog and draft to save.", language: language),
                   isOn:$editor.confirmed).toggleStyle(.checkbox)
            Button(L10n.text("Request approval for “\(title)”",
                id: "component.blogger.requestApproval", language: language)) { perform(action) }
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("blogger-" + action)
                .disabled(!editor.confirmed || (review.save == nil &&
                    (editor.timestamp == nil || (editor.scheduled && editor.date.timeIntervalSinceNow < 121))))
            Text(L10n.text("One use within five minutes. If delivery is unclear, check Blogger before any new request.", language: language))
                .foregroundStyle(DesktopSecondary())
        } else {
            Text(L10n.text("Enable this write in the Blogger connection and area settings.", language: language))
                .foregroundStyle(DesktopSecondary())
        }
    }
}

import AidesCore
import SwiftUI

struct MastoNativeComposer: View {
    let session: MastoNativeSession
    let words: MastoNativeWords
    init(session: MastoNativeSession, words: MastoNativeWords) {
        self.session = session
        self.words = words
        _expanded = ViewState(initialValue:session.preview != nil)
    }

    @ViewState private var expanded: Bool
    @ViewState private var draftMessage: String?
    @ViewState private var confirm: Change?
    private enum Change: String, Identifiable {
        case replace, restore, discard
        var id: String { rawValue }
    }

    private func edit(_ key: WritableKeyPath<MastoDraft,String>) -> Binding<String> {
        Binding(get:{ session.draft[keyPath:key] },set:{ value in
            var copy = session.draft
            copy[keyPath:key] = value
            session.edit(copy)
            draftMessage = nil
        })
    }

    var body: some View {
        DisclosureGroup(words("Compose a post","撰写帖文"),isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:10) {
                Text(words("Use only your own writing. Save explicitly to keep one draft on this Mac.",
                           "仅使用本人原创文字。手动保存后，此账号可在本机保留一份草稿。")).desktopUIFont(.callout)
                TextField(words("Post text","帖文正文"),text:edit(\.body),axis:.vertical)
                    .lineLimit(3...10).desktopInput(.multiline).accessibilityIdentifier("mastodon-body")
                TextField(words("Content warning (optional)","内容警告（可选）"),text:edit(\.warning))
                    .textFieldStyle(.roundedBorder)
                Picker(words("Audience","受众"),selection:edit(\.visibility)) {
                    ForEach(["","private","direct","unlisted","public"],id:\.self) { option in
                        Text(words.audience(option)).tag(option)
                    }
                }.desktopSelectionControl()
                if !session.draft.visibility.isEmpty { Text(words.audience(session.draft.visibility)) }
                TextField(words("Language · two-letter code, e.g. en","语言 · 两位小写代码，如 zh"),text:edit(\.language))
                    .textFieldStyle(.roundedBorder)
                Picker(words("Writing","创作方式"),selection:edit(\.authorship)) {
                    Text(words("Choose…","请选择…")).tag("")
                    Text(words("Written by me","本人撰写")).tag("self")
                    Text(words("AI-assisted","AI 辅助")).tag("assisted")
                }.desktopSelectionControl()
                Text(words("For AI-assisted writing, include #AI separated by spaces. Do not use email addresses or @ in warnings. Direct posts need an explicit mention.",
                           "AI 辅助文字须用空格隔开 #AI。请勿使用邮箱地址或在内容警告中写 @。仅发给被提及账号时必须明确写出提及对象。"))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                Text(verbatim:words("Post","正文") + " \(session.draft.body.utf8.count)/16384 · " +
                    words("Warning","警告") + " \(session.draft.warning.utf8.count)/4096 " + words("bytes","字节"))
                    .desktopUIFont(.caption)
                localDraft
                Button(words("Preview with instance rules","按实例规则预览")) {
                    draftMessage = nil
                    session.requestPreview()
                }.disabled(!session.canPreview).accessibilityIdentifier("mastodon-preview")
                if let preview = session.preview {
                    review(preview)
                        .task(id:preview.expiry) {
                            try? await Task.sleep(for:.seconds(max(0,preview.expiry.timeIntervalSinceNow)))
                            if !Task.isCancelled { session.expirePreview() }
                        }
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
        }
        .fixedSize(horizontal:false,vertical:true)
        .alert(item:$confirm) { change in
            let question: String = switch change {
            case .replace: words("Replace the saved draft?","替换本机已存草稿？")
            case .restore: words("Replace this editor’s text with the saved draft?","用已存草稿替换当前编辑内容？")
            case .discard: words("Delete the saved draft from this Mac?","删除本机已存草稿？")
            }
            return Alert(title:Text(question),primaryButton:.destructive(Text(words("Continue","继续"))) { update(change) },
                         secondaryButton:.cancel())
        }
    }

    @ViewBuilder private var localDraft: some View {
        ViewThatFits(in:.horizontal) {
            HStack { draftControls }.fixedSize(horizontal:true,vertical:false)
            VStack(alignment:.leading) { draftControls }
        }
        if let draftMessage { Text(verbatim:draftMessage).desktopUIFont(.callout) }
    }

    @ViewBuilder private var draftControls: some View {
        Button(words("Save on Mac","保存到本机")) {
            guard !session.locked else { return }
            if MastoDrafts.shared.count(client:session.client,binding:session.binding) == 0 { update(.replace) }
            else { confirm = .replace }
        }.disabled(!session.canSave)
        Button(words("Restore","恢复草稿")) {
            if session.draft == MastoNativeSession.emptyDraft { update(.restore) }
            else { confirm = .restore }
        }
        Button(words("Delete saved draft","删除已存草稿")) { confirm = .discard }
    }

    private func update(_ change: Change) {
        guard !session.locked else { return }
        let store = MastoDrafts.shared, client = session.client, binding = session.binding
        do {
            switch change {
            case .replace:
                try store.save(session.draft,client:client,binding:binding)
                draftMessage = words("Saved in this Mac’s Keychain.","已保存到本机钥匙串。")
            case .restore:
                if let value = try store.load(client:client,binding:binding) {
                    session.edit(value)
                    draftMessage = words("Restored. Preview again before publishing.","已恢复。发布前请重新预览。")
                } else { draftMessage = words("No saved draft here.","本机没有已存草稿。") }
            case .discard:
                try store.discard(client:client,binding:binding)
                draftMessage = words("No draft saved. Editor unchanged.","本机无已存草稿，编辑内容未变。")
            }
        } catch {
            draftMessage = words("Check this Mac’s Keychain and the account’s display access.",
                                 "请检查本机钥匙串和账号展示权限。")
        }
    }

    private func review(_ preview: MastoNativePreview) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Divider()
            Text(words("Review before publishing now","立即发布前核对")).desktopUIFont(.headline)
            Text(verbatim:preview.author + " · " + session.access.account)
            Text(verbatim:words.audience(session.draft.visibility) + " · " + session.draft.language)
            Text(session.draft.authorship == "assisted" ? words("AI-assisted · #AI","AI 辅助 · #AI") : words("Written by me","本人撰写"))
            Text(verbatim:words("May notify · ","可能通知 · ") + (preview.mentions == "none" ? words("No mentions","无提及") : preview.mentions))
            Text(verbatim:words("Content warning · ","内容警告 · ") + (session.draft.warning.isEmpty ? words("None","无") : session.draft.warning))
            Text(verbatim:session.draft.body)
            Text(verbatim:words("Estimated length","预计字数") + " \(preview.count) / \(preview.limit)")
            Text(words("Instance rules","实例规则")).desktopUIFont(.headline)
            Text(verbatim:preview.rules.isEmpty ? words("No rules returned. Check the instance before posting.","未返回规则。请先核对原实例。") : preview.rules)
            if ["mastodon.social","mastodon.online"].contains(session.access.instance) {
                Text(words("Disclose AI use. This instance prohibits accounts primarily posting AI content.",
                           "须披露 AI 使用情况。此实例禁止主要发布 AI 内容的账号。")).foregroundStyle(DesktopWarning())
            }
            Text(words("Only proceed if you have publishing rights and meet the instance rules. Preview valid for up to five minutes.",
                       "请确认你有发布权并符合实例规则。预览最长有效五分钟。")).desktopUIFont(.callout)
            if session.access.allowed.contains("post") {
                Button(words("Review publication…","确认发布…"),action:session.post)
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("mastodon-post")
            } else {
                Text(words("Save your draft first. Enable posting for this account, then preview again.",
                           "请先保存草稿，再为此账号启用发帖权限，然后重新预览。"))
            }
        }
        .fixedSize(horizontal:false,vertical:true)
    }
}

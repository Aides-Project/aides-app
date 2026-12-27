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
    @ViewState private var savedDraft: MastoDraft?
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
                    .desktopInput()
                DesktopPicker(words("Audience","受众"), selection: edit(\.visibility),
                              options: ["","private","direct","unlisted","public"].map {
                    DesktopOption($0, words.audience($0))
                })
                TextField(words("Language (two lowercase letters, e.g. en)","语言（两位小写代码，如 zh）"),text:edit(\.language))
                    .desktopInput()
                if !session.draft.language.isEmpty && !validLanguage {
                    Text(words("Use a valid two-letter language code such as en.", "请输入有效的两位小写语言代码，例如 zh。"))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
                DesktopPicker(words("Writing","创作方式"), selection: edit(\.authorship), options: [
                    .init("", words("Choose…","请选择…")),
                    .init("self", words("Written by me","本人撰写")),
                    .init("assisted", words("AI-assisted","AI 辅助"))
                ])
                draftGuidance
                localDraft
                Text(words("Preview checks the rules on \(session.access.instance) without posting.",
                           "预览将核对 \(session.access.instance) 的规则，不会发帖。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Button(words("Preview with instance rules","按实例规则预览")) {
                    draftMessage = nil
                    session.requestPreview()
                }.disabled(!session.canPreview).accessibilityIdentifier("mastodon-preview")
                if let preview = session.preview { review(preview) }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.top,6)
        }
        .fixedSize(horizontal:false,vertical:true)
        .preference(key: SettingsDraftKey.self, value: session.draft != MastoNativeSession.emptyDraft && session.draft != savedDraft)
        .preference(key: SettingsBusyKey.self, value: confirm != nil || session.pending != nil || (session.busy && session.preview != nil))
        .alert(item:$confirm) { change in
            let question: String = switch change {
            case .replace: words("Replace the saved draft?","替换本机已存草稿？")
            case .restore: words("Replace this editor’s text with the saved draft?","用已存草稿替换当前编辑内容？")
            case .discard: words("Delete the saved draft from this Mac?","删除本机已存草稿？")
            }
            let action = switch change {
            case .replace: words("Replace saved draft", "替换已存草稿")
            case .restore: words("Replace editor text", "替换当前编辑内容")
            case .discard: words("Delete saved draft", "删除已存草稿")
            }
            return Alert(title:Text(question),message: Text(verbatim: session.access.account),
                         primaryButton:.destructive(Text(action)) { update(change) },
                         secondaryButton:.cancel())
        }
    }

    private var validLanguage: Bool {
        let code = session.draft.language
        return code.wholeMatch(of: /[a-z]{2}/) != nil &&
            Locale.LanguageCode.isoLanguageCodes.contains(Locale.LanguageCode(code))
    }

    @ViewBuilder private var draftGuidance: some View {
        let draft = session.draft
        if draft.authorship == "assisted" {
            Text(words("Include #AI separated by spaces.", "请用空格隔开 #AI，标明 AI 辅助创作。"))
        }
        if draft.visibility == "direct" {
            Text(words("Mention the intended recipients in the post.", "请在正文中明确提及收件账号。"))
        }
        if !draft.body.isEmpty, MastoNativePreview.recipients(draft.body) == nil {
            Text(words("Check mentions and remove email addresses.", "请核对提及对象，并移除邮箱地址。"))
                .foregroundStyle(DesktopWarning())
        }
        if !draft.warning.isEmpty {
            Text(words("Use one line without @ or leading and trailing spaces in warnings.",
                       "内容警告须为单行，不能包含 @ 或首尾空格。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        ServiceFacts([words("Post","正文") + " \(draft.body.utf8.count)/16384 B",
                      words("Warning","警告") + " \(draft.warning.utf8.count)/4096 B"])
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
                savedDraft = session.draft
                draftMessage = words("Saved in this Mac’s Keychain.","已保存到本机钥匙串。")
            case .restore:
                if let value = try store.load(client:client,binding:binding) {
                    session.edit(value)
                    savedDraft = value
                    draftMessage = words("Restored. Preview again before publishing.","已恢复。发布前请重新预览。")
                } else { draftMessage = words("No saved draft here.","本机没有已存草稿。") }
            case .discard:
                try store.discard(client:client,binding:binding)
                savedDraft = nil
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
            Text(verbatim: preview.author)
            Text(verbatim: session.access.account).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            Text(verbatim: words.audience(session.draft.visibility))
            ServiceFacts([session.draft.language, session.draft.authorship == "assisted" ?
                            words("AI-assisted (#AI)","AI 辅助（#AI）") : words("Written by me","本人撰写")])
            if preview.mentions == "none" {
                Text(words("No mentions","无提及"))
            } else {
                Text(words("May notify","可能通知")).desktopUIFont(.headline)
                Text(verbatim: preview.mentions)
            }
            if !session.draft.warning.isEmpty {
                Text(words("Content warning","内容警告")).desktopUIFont(.headline)
                Text(verbatim: session.draft.warning)
            }
            Text(verbatim:session.draft.body).desktopContentFont()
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

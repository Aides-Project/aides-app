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
    @ViewState private var draftMessage: DraftMessage?
    @ViewState private var savedDraft: MastoDraft?
    @ViewState private var confirm: Change?
    private enum DraftMessage {
        case saved, restored, missing, deleted, access

        func label(in language: AppLanguage) -> String {
            switch self {
            case .saved: L10n.text("Saved in this Mac’s Keychain.", id: "component.masto.draft.saved", language: language)
            case .restored: L10n.text("Restored. Preview again before publishing.",
                id: "component.masto.draft.restored", language: language)
            case .missing: L10n.text("No saved draft here.", id: "component.masto.draft.missing", language: language)
            case .deleted: L10n.text("No draft saved. Editor unchanged.", id: "component.masto.draft.deleted", language: language)
            case .access: L10n.text("Check this Mac’s Keychain and the account’s display access.",
                id: "component.masto.draft.access", language: language)
            }
        }
    }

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
        DisclosureGroup(L10n.text("Compose a post",
            id: "component.masto.composer.title", language: words.language),isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:10) {
                Text(L10n.text("Use only your own writing. Save explicitly to keep one draft on this Mac.",
                    id: "component.masto.composer.localDraft", language: words.language)).desktopUIFont(.callout)
                TextField(L10n.text("Post text",
                    id: "component.masto.composer.body", language: words.language),text:edit(\.body),axis:.vertical)
                    .lineLimit(3...10).desktopInput(.multiline).accessibilityIdentifier("mastodon-body")
                TextField(L10n.text("Content warning (optional)",
                    id: "component.masto.composer.warning", language: words.language),text:edit(\.warning))
                    .desktopInput()
                DesktopPicker(L10n.text("Audience",
                    id: "component.masto.composer.audience", language: words.language), selection: edit(\.visibility),
                              options: ["","private","direct","unlisted","public"].map {
                    DesktopOption($0, words.audience($0))
                })
                TextField(L10n.text("Language (two lowercase letters, e.g. en)",
                    id: "component.masto.composer.language", language: words.language),text:edit(\.language))
                    .desktopInput()
                if !session.draft.language.isEmpty && !validLanguage {
                    Text(L10n.text("Use a valid two-letter language code such as en.",
                        id: "component.masto.composer.invalidLanguage", language: words.language))
                        .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
                DesktopPicker(L10n.text("Writing",
                    id: "component.masto.composer.authorship", language: words.language), selection: edit(\.authorship), options: [
                    .init("", L10n.text("Choose…", id: "component.masto.composer.choose", language: words.language)),
                    .init("self", L10n.text("Written by me", id: "component.masto.composer.ownWork", language: words.language)),
                    .init("assisted", L10n.text("AI-assisted", id: "component.masto.composer.assisted", language: words.language))
                ])
                draftGuidance
                localDraft
                Text(L10n.text("Preview checks the rules on \(session.access.instance) without posting.",
                    id: "component.masto.composer.previewNotice", language: words.language))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Button(L10n.text("Preview with instance rules", id: "component.masto.composer.preview", language: words.language)) {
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
            case .replace: L10n.text("Replace the saved draft?",
                id: "component.masto.draft.confirmReplace", language: words.language)
            case .restore: L10n.text("Replace this editor’s text with the saved draft?",
                id: "component.masto.draft.confirmRestore", language: words.language)
            case .discard: L10n.text("Delete the saved draft from this Mac?",
                id: "component.masto.draft.confirmDelete", language: words.language)
            }
            let action = switch change {
            case .replace: L10n.text("Replace saved draft", id: "component.masto.draft.replace", language: words.language)
            case .restore: L10n.text("Replace editor text", id: "component.masto.draft.restoreEditor", language: words.language)
            case .discard: L10n.text("Delete saved draft", id: "component.masto.draft.delete", language: words.language)
            }
            return Alert(title:Text(question),message: Text(verbatim: session.access.account),
                         primaryButton:.destructive(Text(action)) { update(change) },
                         secondaryButton:.cancel(Text(L10n.text("Cancel", language: words.language))))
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
            Text(L10n.text("Include #AI separated by spaces.", id: "component.masto.composer.includeAI", language: words.language))
        }
        if draft.visibility == "direct" {
            Text(L10n.text("Mention the intended recipients in the post.",
                id: "component.masto.composer.mention", language: words.language))
        }
        if !draft.body.isEmpty, MastoNativePreview.recipients(draft.body) == nil {
            Text(L10n.text("Check mentions and remove email addresses.",
                id: "component.masto.composer.checkMentions", language: words.language))
                .foregroundStyle(DesktopWarning())
        }
        if !draft.warning.isEmpty {
            Text(L10n.text("Use one line without @ or leading and trailing spaces in warnings.",
                id: "component.masto.composer.warningFormat", language: words.language))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        ServiceFacts([
            L10n.text("Post \(words.number(draft.body.utf8.count))/\(words.number(16_384)) B",
                      id: "component.masto.composer.postSize", language: words.language),
            L10n.text("Warning \(words.number(draft.warning.utf8.count))/\(words.number(4_096)) B",
                      id: "component.masto.composer.warningSize", language: words.language)
        ])
    }

    @ViewBuilder private var localDraft: some View {
        ViewThatFits(in:.horizontal) {
            HStack { draftControls }.fixedSize(horizontal:true,vertical:false)
            VStack(alignment:.leading) { draftControls }
        }
        if let draftMessage { Text(verbatim: draftMessage.label(in: words.language)).desktopUIFont(.callout) }
    }

    @ViewBuilder private var draftControls: some View {
        Button(L10n.text("Save on Mac", id: "component.masto.draft.save", language: words.language)) {
            guard !session.locked else { return }
            if MastoDrafts.shared.count(client:session.client,binding:session.binding) == 0 { update(.replace) }
            else { confirm = .replace }
        }.disabled(!session.canSave)
        Button(L10n.text("Restore", id: "component.masto.draft.restore", language: words.language)) {
            if session.draft == MastoNativeSession.emptyDraft { update(.restore) }
            else { confirm = .restore }
        }
        Button(L10n.text("Delete saved draft", id: "component.masto.draft.delete", language: words.language)) { confirm = .discard }
    }

    private func update(_ change: Change) {
        guard !session.locked else { return }
        let store = MastoDrafts.shared, client = session.client, binding = session.binding
        do {
            switch change {
            case .replace:
                try store.save(session.draft,client:client,binding:binding)
                savedDraft = session.draft
                draftMessage = .saved
            case .restore:
                if let value = try store.load(client:client,binding:binding) {
                    session.edit(value)
                    savedDraft = value
                    draftMessage = .restored
                } else { draftMessage = .missing }
            case .discard:
                try store.discard(client:client,binding:binding)
                savedDraft = nil
                draftMessage = .deleted
            }
        } catch {
            draftMessage = .access
        }
    }

    private func review(_ preview: MastoNativePreview) -> some View {
        VStack(alignment:.leading,spacing:8) {
            Divider()
            Text(L10n.text("Review before publishing now",
                id: "component.masto.review.title", language: words.language)).desktopUIFont(.headline)
            Text(verbatim: preview.author)
            Text(verbatim: session.access.account).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            Text(verbatim: words.audience(session.draft.visibility))
            let authorship = session.draft.authorship == "assisted"
                ? L10n.text("AI-assisted (#AI)", id: "component.masto.review.assisted", language: words.language)
                : L10n.text("Written by me", id: "component.masto.composer.ownWork", language: words.language)
            ServiceFacts([session.draft.language, authorship])
            if preview.mentions == "none" {
                Text(L10n.text("No mentions", id: "component.masto.review.noMentions", language: words.language))
            } else {
                Text(L10n.text("May notify",
                    id: "component.masto.review.mayNotify", language: words.language)).desktopUIFont(.headline)
                Text(verbatim: preview.mentions)
            }
            if !session.draft.warning.isEmpty {
                Text(L10n.text("Content warning",
                    id: "component.masto.post.warning", language: words.language)).desktopUIFont(.headline)
                Text(verbatim: session.draft.warning)
            }
            Text(verbatim:session.draft.body).desktopContentFont()
            Text(verbatim:L10n.text("Estimated length \(words.number(preview.count)) / \(words.number(preview.limit))",
                id: "component.masto.review.length", language: words.language))
            Text(L10n.text("Instance rules", id: "component.masto.review.rules", language: words.language)).desktopUIFont(.headline)
            Text(verbatim:preview.rules.isEmpty
                ? L10n.text("No rules returned. Check the instance before posting.",
                            id: "component.masto.review.noRules", language: words.language)
                : preview.rules)
            if ["mastodon.social","mastodon.online"].contains(session.access.instance) {
                Text(L10n.text("Disclose AI use. This instance prohibits accounts primarily posting AI content.",
                    id: "component.masto.review.discloseAI", language: words.language)).foregroundStyle(DesktopWarning())
            }
            Text(L10n.text("Only proceed if you have publishing rights and meet the instance rules. Preview valid for up to five minutes.",
                id: "component.masto.review.rights", language: words.language)).desktopUIFont(.callout)
            if session.access.allowed.contains("post") {
                Button(L10n.text("Review publication…",
                    id: "component.masto.review.publish", language: words.language),action:session.post)
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("mastodon-post")
            } else {
                Text(L10n.text("Save your draft first. Enable posting for this account, then preview again.",
                    id: "component.masto.review.enablePosting", language: words.language))
            }
        }
        .fixedSize(horizontal:false,vertical:true)
    }
}

import AidesCore
import AppKit

@MainActor enum SensitiveMessageReview {
    static func confirm(_ draft: String, chatID: UUID, route: ChatModelRoute, selected: Bool) throws -> SensitiveReplyConsent? {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        switch ModelContent.classify(text) {
        case .ordinary: return nil
        case .credential:
            throw StorageError(L10n.text("Remove passwords, verification codes and credentials before continuing."))
        case .localOnly:
            guard !route.kind.isLocal else { return nil }
            throw StorageError(L10n.text("Sensitive material was withheld. Remove the details or select a local model."))
        case .sensitive:
            guard !route.kind.isLocal else { return nil }
        }
        guard !selected, let provider = route.method?.provider.name else {
            throw StorageError(L10n.text("Clear the selected references or choose a local model before sending sensitive details."))
        }
        let stored = UserDefaults.standard.object(forKey: DesktopTypography.contentKey) as? Int
        let type = DesktopTypography(content: stored ?? DesktopTypography.defaultContentSize)
        let alert = try panel(text: text, provider: provider, model: route.model, type: type)
        guard alert.runModal() == .alertSecondButtonReturn else { throw CancellationError() }
        return SensitiveReplyConsent(text: text, chatID: chatID, route: route)
    }

    static func panel(text: String, provider: String, model: String, type: DesktopTypography) throws -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.text("Send sensitive details for one reply?")
        alert.informativeText = provider + " · " + model + "\n" +
            L10n.text("The model will receive this message to answer your question once. Cancel to remove details or choose a local model.")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 410, height: 154)
        guard let preview = scroll.documentView as? NSTextView else { throw CancellationError() }
        preview.isEditable = false
        preview.isRichText = false
        preview.font = .systemFont(ofSize: type.contentSize)
        preview.string = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: L10n.text("Cancel")).keyEquivalent = "\r"
        alert.addButton(withTitle: L10n.text("Send Once"))
        return alert
    }
}

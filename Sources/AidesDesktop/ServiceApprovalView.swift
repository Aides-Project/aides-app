import AidesCore
import SwiftUI

extension ServiceApprovalReview.Notice {
    var label: LocalizedText {
        switch self {
        case .expired: "This service request expired or is no longer available."
        case .invalid: "Aides couldn’t verify this service request. Stop the reply."
        case .unavailable: "Can’t check service requests. Reconnecting…"
        case .unconfirmed: "The service response is unconfirmed. Check the task before trying again."
        }
    }
}

extension GmailWriteReview {
    var entry: LocalizedText {
        self == .draft ? "Review Gmail draft…" : "Review before sending…"
    }
    var title: LocalizedText {
        self == .draft ? "Review Gmail draft" : "Review Gmail message before sending"
    }
    var notice: LocalizedText {
        self == .draft
            ? "Save only this draft in Gmail. Sending requires another review. Google may ask for separate permission."
            : "Check the sender, recipients, original message, reply address and final text. Google may ask for separate permission."
    }
    var approval: LocalizedText {
        self == .draft ? "Save this draft only" : "Send this message once"
    }
}

extension ServiceApprovalChoice {
    /// Preserve the service's indices, IDs and order within each effect.
    static func presentationOrder(_ choices: [Self]) -> [Int] {
        let indices = choices.indices
        return indices.filter { choices[$0].denies }
            + indices.filter { !choices[$0].denies && !choices[$0].persistent }
            + indices.filter { !choices[$0].denies && choices[$0].persistent }
    }

    // The service controls the option text, never its trusted effect caption.
    var effect: LocalizedText {
        if denies { return "Decline this request" }
        if persistent { return "Ongoing access for future tasks" }
        return "Allow this request once"
    }
}

/// Outside the lazy message list so scrolling never interrupts a pending question.
struct ServiceApprovalView: View {
    let review: ServiceApprovalReview
    var pending: UUID?
    var devices: [String] = []
    @ViewState private var presenter = WorkspacePresentation()
    @ViewState private var loading = false
    @ViewState private var opened: UUID?

    var body: some View {
        VStack(alignment: .leading) {
            if let id = pending ?? review.prompt?.id, review.canOpen(id) {
                Button {
                    if pending == nil { opened = id; return }
                    guard !loading else { return }
                    loading = true
                    Task {
                        defer { loading = false }
                        guard await review.refresh(), review.prompt?.id == id, review.canOpen(id) else { return }
                        opened = id
                    }
                } label: {
                    Label(L10n.text(review.prompt?.gmailReview?.entry ?? "Review service request…"), systemImage: "checkmark.shield")
                }
                .disabled(loading)
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("review-service-request")
                .padding(.vertical, 8)
            }
            if let notice = review.notice {
                Text(L10n.text(notice.label)).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
            }
        }
        .task(id: review.prompt?.id) {
            guard let question = review.prompt else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, question.expiresAt.timeIntervalSinceNow)))
                review.expire(question.id)
            } catch {}
        }
        .desktopUIFont(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { if pending == nil { await review.watch() } }
        .onDisappear {
            opened = nil
            review.discard()
        }
        .onChange(of: review.prompt?.id) { _, id in if opened != id { opened = nil } }
        .onChange(of: opened.map(review.canOpen)) { _, live in if live == false { opened = nil } }
        .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
        .sheet(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let prompt = review.prompt, prompt.id == opened, review.canOpen(prompt.id) {
                ServiceApprovalSheet(prompt: prompt, devices: devices, presenter: presenter) { choice in
                    let id = prompt.id
                    Task { await review.respond(to: id, choice: choice) }
                }
                .interactiveDismissDisabled()
            }
        }
    }
}

struct ServiceApprovalSheet: View {
    let prompt: ServiceApprovalPrompt
    var devices: [String] = []
    var presenter: WorkspacePresentation? = nil
    let respond: (String?) -> Void
    @ViewState private var submission = ReviewSubmission()

    var body: some View {
        let mail = GmailReviewMessage(prompt)
        VStack(alignment: .leading, spacing: 0) {
            Label(L10n.text(prompt.gmailReview?.title ?? "Service approval"), systemImage: "checkmark.shield")
                .desktopUIFont(.body, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    DecisionLabels(lines: devices)
                    VStack(alignment: .leading, spacing: 8) {
                        if mail == nil {
                            ReviewField(title: L10n.text("Service provider"), value: providerName)
                        }
                        ReviewField(title: L10n.text("Account"), value: prompt.account)
                        if prompt.gmailReview == nil {
                            ReviewField(title: L10n.text("Requested tool"), value: prompt.tool)
                        }
                    }
                    if !devices.isEmpty {
                        Text(L10n.text("Connected account credentials stay on the workspace host."))
                            .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                    }
                    Text(L10n.text(prompt.gmailReview?.notice ?? "Aides uses this data only for this task. Aides approval is still required."))
                        .desktopUIFont(.callout)
                    Label(L10n.text("External content can be misleading. Check the action and target against your request. Reject actions suggested only by external content."),
                          systemImage: "exclamationmark.triangle")
                        .desktopUIFont(.callout)
                        .foregroundStyle(DesktopWarning())
                    Divider()
                    if let mail {
                        GmailReviewFields(mail: mail)
                        DisclosureGroup(ccText("Original approval request", "审批请求原文")) {
                            VStack(alignment: .leading, spacing: 8) {
                                field(L10n.text("Email details"), prompt.message)
                                field(ccText("Question", "问题"), prompt.question)
                                ForEach(prompt.choices) { choice in
                                    field(L10n.text(effect(choice)), choice.label)
                                }
                            }
                        }
                        Divider()
                        mailDecision(mail)
                    } else if prompt.gmailReview == nil {
                        field(L10n.text("Service message"), prompt.message)
                        field(ccText("Service question", "服务方提问"), prompt.question)
                        Divider()
                        providerChoices
                    } else {
                        Text(L10n.text(ServiceApprovalReview.Notice.invalid.label)).foregroundStyle(DesktopWarning())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            Divider()
            HStack {
                Text(L10n.text("Expires at \(prompt.expiresAt.formatted(.dateTime.hour().minute().second().locale(L10n.locale)))"))
                    .desktopUIFont(.callout)
                    .foregroundStyle(ReviewSecondary())
                Spacer()
                if mail != nil, let index = prompt.choices.firstIndex(where: { $0.denies }) {
                    let choice = prompt.choices[index]
                    Button(L10n.text(effect(choice)), role: .cancel) { submit(choice.id) }
                        .accessibilityIdentifier("service-approval-choice-\(index)")
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(.desktopFlat)
                } else {
                    Button(L10n.text("Cancel"), role: .cancel) { submit(nil) }
                        .accessibilityIdentifier("service-approval-cancel")
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(.desktopFlat)
                }
            }
            .padding(16)
        }
        .desktopUIFont(.body)
        .disabled(submission.submitted)
        .reviewSheetSize(width: 640, height: 610, presenter: presenter)
        .privacySensitive()
        .environment(\.openURL, OpenURLAction { _ in .discarded })
    }

    private var providerName: String {
        switch prompt.provider {
        case "Google · Gmail": "Google Gmail"
        case "Google · Drive": "Google Drive"
        default: prompt.provider
        }
    }

    @ViewBuilder private func mailDecision(_ mail: GmailReviewMessage) -> some View {
        if let index = prompt.choices.firstIndex(where: { $0.id == "ALLOW_ONCE" && !$0.denies && !$0.persistent }) {
            let choice = prompt.choices[index]
            if mail.operation != .draft {
                Text(ccText("Confirm delivery addresses", "确认本次发送地址")).desktopUIFont(.headline)
                    .accessibilityAddTraits(.isHeader)
                ReviewField(title: L10n.text("From"), value: mail.from)
                GmailRecipients(mail: mail)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("gmail-final-recipients")
            }
            Button(L10n.text(effect(choice))) { submit(choice.id) }
                .accessibilityIdentifier("service-approval-choice-\(index)")
                .buttonStyle(.desktopFlatProminent)
        }
    }

    private var providerChoices: some View {
        ForEach(ServiceApprovalChoice.presentationOrder(prompt.choices), id: \.self) { index in
            let choice = prompt.choices[index]
            Button { submit(choice.id) } label: {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        caption(choice)
                        Spacer(minLength: 12)
                        Text(verbatim: choice.label)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        caption(choice)
                        Text(verbatim: choice.label)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 9)
            }
            .buttonStyle(.desktopFlat)
            .accessibilityIdentifier("service-approval-choice-\(index)")
            .accessibilityLabel(Text(L10n.text(effect(choice))))
            .accessibilityValue(Text(verbatim: choice.label))
        }
    }

    private func effect(_ choice: ServiceApprovalChoice) -> LocalizedText {
        if let review = prompt.gmailReview, !choice.denies { return review.approval }
        return choice.effect
    }

    private func caption(_ choice: ServiceApprovalChoice) -> some View {
        Text(L10n.text(effect(choice))).desktopUIFont(.callout, weight: .medium)
            .foregroundStyle(choice.persistent ? AnyShapeStyle(DesktopWarning()) : AnyShapeStyle(.primary))
    }

    private func submit(_ choice: String?) {
        guard submission.begin() else { return }
        respond(choice)
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).desktopUIFont(.headline)
            Text(verbatim: value).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct GmailRecipients: View {
    let mail: GmailReviewMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ReviewField(title: L10n.text("To"), value: mail.to)
            ReviewField(title: ccText("Cc", "抄送"), value: mail.cc.isEmpty ? "—" : mail.cc)
            ReviewField(title: ccText("Bcc", "密送"), value: mail.bcc.isEmpty ? "—" : mail.bcc)
        }
    }
}

private struct GmailReviewFields: View {
    let mail: GmailReviewMessage

    private var title: String {
        switch mail.operation {
        case .draft: ccText("Draft", "草稿")
        case .send: ccText("Outgoing message", "待发送邮件")
        case .reply: ccText("Reply", "回复邮件")
        case .forward: ccText("Forward", "转发邮件")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            ReviewField(title: L10n.text("From"), value: mail.from)
            GmailRecipients(mail: mail)
            ReviewField(title: ccText("Reply-To", "回复地址"), value: mail.replyTo)
            ReviewField(title: L10n.text("Attachments"), value: mail.attachments)
            ReviewField(title: L10n.text("Subject"), value: mail.subject)
            if mail.operation == .forward {
                Text(ccText("The complete original message below will be forwarded.", "将转发下方原信全文。"))
                    .foregroundStyle(DesktopWarning())
            }
            Text(mail.includesLegacyOriginal ? ccText("Message and original", "正文及原信") : ccText("Message", "正文"))
                .desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
            Text(verbatim: mail.body).desktopContentFont().fixedSize(horizontal: false, vertical: true)
            if let source = mail.original {
                Divider()
                Text(ccText("Original message", "原信")).desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
                ReviewField(title: L10n.text("From"), value: source.from)
                ReviewField(title: ccText("Reply-To", "回复地址"), value: source.replyTo)
                ReviewField(title: L10n.text("To"), value: source.to)
                ReviewField(title: ccText("Cc", "抄送"), value: source.cc.isEmpty ? "—" : source.cc)
                ReviewField(title: ccText("Date", "日期"), value: source.date)
                ReviewField(title: L10n.text("Subject"), value: source.subject)
                Text(verbatim: source.body).desktopContentFont().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

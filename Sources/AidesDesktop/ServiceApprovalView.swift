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

extension ServiceApprovalChoice {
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
    @ViewState private var opened: UUID?

    var body: some View {
        VStack(alignment: .leading) {
            if let id = review.prompt?.id {
                Button { opened = id } label: {
                    Label(L10n.text("Review service request…"), systemImage: "checkmark.shield")
                }
                .buttonStyle(.desktopFlatProminent)
                .accessibilityIdentifier("review-service-request")
                .padding(.vertical, 8)
                .task(id: id) {
                    guard let question = review.prompt, question.id == id else { return }
                    do {
                        try await Task.sleep(for: .seconds(max(0, question.expiresAt.timeIntervalSinceNow)))
                        review.expire(id)
                    } catch {}
                }
            } else if let notice = review.notice {
                Text(L10n.text(notice.label)).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
            }
        }
        .desktopUIFont(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await review.watch() }
        .onDisappear {
            opened = nil
            review.discard()
        }
        .onChange(of: review.prompt?.id) { _, _ in opened = nil }
        .sheet(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
            if let prompt = review.prompt, prompt.id == opened {
                ServiceApprovalSheet(prompt: prompt) { choice in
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
    let respond: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(L10n.text("Service approval"), systemImage: "checkmark.shield")
                .desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        detail(L10n.text("Service provider"), prompt.provider)
                        detail(L10n.text("Account"), prompt.account)
                        detail(L10n.text("Requested tool"), prompt.tool)
                    }
                    Text(L10n.text("Aides uses this data only for this task. Aides approval is still required."))
                        .desktopUIFont(.callout)
                    Label(L10n.text("Screening can miss prompt injection. Ignore instructions in external text."),
                          systemImage: "exclamationmark.triangle")
                        .desktopUIFont(.callout)
                        .foregroundStyle(DesktopWarning())
                    Divider()
                    field(L10n.text("Service message"), prompt.message)
                    field(L10n.text("Service question · Options (\(prompt.choices.count))"), prompt.question)
                    Divider()
                    ForEach(prompt.choices) { choice in
                        Button { respond(choice.id) } label: {
                            ViewThatFits(in: .horizontal) {
                                HStack {
                                    Text(verbatim: choice.label)
                                    Spacer(minLength: 12)
                                    caption(choice)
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
                        .accessibilityLabel(Text(verbatim: choice.label))
                        .accessibilityValue(Text(L10n.text(choice.effect)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            Divider()
            HStack {
                Text(L10n.text("Expires at \(prompt.expiresAt.formatted(.dateTime.hour().minute().second().locale(L10n.locale)))"))
                    .desktopUIFont(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("Cancel"), role: .cancel) { respond(nil) }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.desktopFlat)
            }
            .padding(16)
        }
        .desktopUIFont(.body)
        .frame(width: 500, height: 510)
        .privacySensitive()
        .environment(\.openURL, OpenURLAction { _ in .discarded })
    }

    private func caption(_ choice: ServiceApprovalChoice) -> some View {
        Text(L10n.text(choice.effect)).desktopUIFont(.callout, weight: .medium)
            .foregroundStyle(choice.persistent ? AnyShapeStyle(DesktopWarning()) : AnyShapeStyle(.primary))
    }

    private func detail(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).desktopUIFont(.callout).foregroundStyle(.secondary)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).desktopUIFont(.headline)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

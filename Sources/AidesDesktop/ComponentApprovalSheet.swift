import AidesCore
import SwiftUI

/// Operation IDs are local to a connector. Do not interpret verbs or use
/// another installation’s vocabulary, even for an apparently common ID.
struct ReceiptOperationTitle {
    let name: String
    private let id: String
    private let effects: [String]

    @MainActor init?(_ id: String, page: ComponentJSON, client: ComponentClient) {
        let bindings = client.bindings
        let sources = bindings.filter { $0.fieldID == page.text("connector") }
        let packages = client.installations.filter { $0.fieldID == page.text("installation") }
        guard !id.isEmpty, page.flag("enabled"), ["view", "widget"].contains(page.text("kind")),
              bindings.filter({ $0.fieldID == page.fieldID }) == [page],
              !client.pagePresentation(page).needsReview,
              sources.count == 1, let source = sources.first,
              source.strings("operations").contains(where: { $0.utf8.elementsEqual(id.utf8) }),
              packages.count == 1, let package = packages.first, package.canJoinArea,
              let connector = package["connectors"]?[source.text("entry")] else { return nil }
        let matches = connector.items("operations").filter { $0.fieldID.utf8.elementsEqual(id.utf8) }
        guard matches.count == 1, let operation = matches.first, !operation.text("name").trimmed.isEmpty else { return nil }
        let label = ComponentFeatureChoices(row: source, item: package).label(operation)
        guard !label.trimmed.isEmpty, label != id else { return nil }
        self.id = id
        name = label
        effects = operation.strings("effects")
    }

    func matches(_ fields: OperationReview) -> Bool {
        fields.operation.utf8.elementsEqual(id.utf8) && Set(fields.effects) == Set(effects)
    }
}

struct ComponentApprovalSheet: View {
    let source: String
    let summary: String
    let detail: ComponentJSON?
    var devices: [String] = []
    var presenter: WorkspacePresentation? = nil
    var expires: Date? = nil
    var operationTitle: ReceiptOperationTitle? = nil
    var project: String? = nil
    var cancelEffect: ReviewCancelEffect = .deny
    let decide: (Bool?) -> Void
    @ViewState private var submission = ReviewSubmission()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(L10n.text("Review operation"), systemImage: "checkmark.shield")
                .desktopUIFont(.body, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
                .padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let project { ReviewField(title: L10n.text("Project"), value: project) }
                    let fields = OperationReview(summary: summary, detail: detail)
                    if let fields {
                        if let operationTitle, operationTitle.matches(fields) {
                            reviewField("Operation", operationTitle.name)
                        } else {
                            reviewField("Operation", fields.operation)
                        }
                        reviewField("Effects", fields.effects.map(OperationReview.label).joined(separator: "\n"))
                        reviewField("Destination", fields.destination)
                        reviewField("Account", fields.account)
                        if !fields.account.isEmpty && !devices.isEmpty {
                            Text(L10n.text("Connected account credentials stay on the workspace host."))
                                .desktopUIFont(.callout).foregroundStyle(ReviewSecondary())
                        }
                    }
                    DecisionLabels(lines: devices)
                    if let expires { ApprovalExpiry(date: expires) }
                    reviewField("Source", source)
                    Divider()
                    if let fields {
                        reviewField("Resources", fields.resources.joined(separator: "\n"))
                        reviewField("Content", fields.arguments == "{}" ? L10n.text("No additional parameters") : fields.arguments)
                        DisclosureGroup(L10n.text("Original request summary")) {
                            Text(verbatim: summary).desktopCodeFont().fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(L10n.text("Operation, effects, destination and content")).desktopUIFont(.headline)
                        Text(verbatim: summary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 16)
                .textSelection(.enabled)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text(cancelEffect.notice)).desktopUIFont(.callout)
                    .foregroundStyle(ReviewSecondary()).fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack { cancel; Spacer(); decisions }
                    VStack(alignment: .trailing, spacing: 6) {
                        cancel
                        HStack { decisions }
                    }.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.vertical, 12)
            .disabled(submission.submitted)
        }
        .desktopUIFont(.body)
        .padding(.horizontal, 16)
        .reviewSheetSize(presenter: presenter)
        .environment(\.locale, L10n.locale)
        .environment(\.layoutDirection, DesktopLocalization.shared.language.layoutDirection)
        .privacySensitive()
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .background {
            // At other call sites nil *denies* the request. Those reviews
            // must never intercept the backdrop, including embedded reviews.
            if cancelEffect == .leavePending {
                PendingReviewExit(submitted: submission.submitted) { submit(nil) }
            }
        }
    }

    private struct PendingReviewExit: View {
        @Environment(\.isEnabled) private var enabled
        let submitted: Bool
        let close: @MainActor () -> Void

        var body: some View {
            Color.clear.allowsHitTesting(false)
                .modalBackdropDismiss(disabled: !enabled || submitted, perform: close)
        }
    }

    private var cancel: some View {
        Button(cancelEffect == .deny ? L10n.text("Cancel") : L10n.text("Close"), role: .cancel) {
            submit(nil)
        }
        .keyboardShortcut(.cancelAction)
        .buttonStyle(.desktopFlat)
        .accessibilityIdentifier("component-review-cancel")
        .accessibilityHint(L10n.text(cancelEffect.notice))
    }

    @ViewBuilder private var decisions: some View {
        Button(L10n.text("Deny"), role: .destructive) { submit(false) }.buttonStyle(.desktopFlat)
            .accessibilityIdentifier("component-review-deny")
        Button(L10n.text("Allow once")) { submit(true) }.buttonStyle(.desktopFlatProminent)
            .accessibilityIdentifier("component-review-allow")
    }

    private func submit(_ choice: Bool?) {
        guard submission.begin() else { return }
        decide(choice)
    }

    @ViewBuilder private func reviewField(_ label: LocalizedText, _ value: String) -> some View {
        if !value.isEmpty { ReviewField(title: L10n.text(label), value: value) }
    }
}

struct ApprovalExpiry: View {
    let date: Date
    var body: some View {
        Text(L10n.text("Expires at \(date.formatted(.dateTime.month().day().hour().minute().second().locale(L10n.locale)))"))
            .desktopUIFont(.callout)
    }
}

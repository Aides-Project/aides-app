import AidesCore
import SwiftUI

/// A selection freezes one page of one account. Even a verified response
/// merely enables the next review. It never starts a second request.
struct InboxReview {
    private let session = UUID()
    let epoch: UUID
    let binding: ComponentJSON
    let rows: [ComponentJSON]
    let actions: [ComponentJSON]
    var selected = Set<String>()
    var destination = ""
    private(set) var action: ComponentJSON?
    private(set) var targets: [ComponentJSON] = []
    private(set) var verified = 0
    private(set) var submitted = false

    private static let marks = ["read","unread","star","unstar"]

    /// Expand only the row-bound action with its exact required picker. The
    /// entries are menu choices, never replacement actions sent to the host.
    private static func expanded(_ action: ComponentJSON, controls:[ComponentJSON]) -> [ComponentJSON] {
        guard action == .object(["id":.string("mark"),"name":.string("@l10n:operation.mark"),"operation":.string("change"),
            "input":.object(["id":.string("$row.id"),"version":.string("$row.version"),"change":.string("$state.marking")])])
        else { return [] }
        func hasPicker(_ nodes:[ComponentJSON]) -> Bool {
            nodes.contains { node in
                node == .object(["id":.string("marking"),"type":.string("picker"),"title":.string("@l10n:field.marking"),
                    "required":.bool(true),"options":.array(marks.map(ComponentJSON.string)),
                    "optionLabels":.array(marks.map { .string("@l10n:operation." + $0) })]) ||
                    hasPicker(node.items("children"))
            }
        }
        guard hasPicker(controls) else { return [] }
        return marks.map { action.updating("name",.string("@l10n:operation." + $0)).updating("marking",.string($0)) }
    }

    init?(epoch:UUID, account:InboxAccount, rows:[ComponentJSON], actions:[ComponentJSON], controls:[ComponentJSON] = []) {
        guard (1...50).contains(rows.count), Set(rows.map(\.fieldID)).count == rows.count,
              rows.allSatisfy({ !$0.fieldID.isEmpty && !$0.text("version").isEmpty }) else { return nil }
        self.epoch = epoch
        self.binding = account.binding
        self.rows = rows
        self.actions = actions.flatMap { action -> [ComponentJSON] in
            if account.operations.contains("change"), action.fieldID == "mark" {
                return Self.expanded(action, controls:controls)
            }
            let id = action.fieldID
            let operation = id == "trash" ? "trash" : "change"
            guard ["read","unread","star","unstar","archive","restore","move","trash"].contains(id),
                  account.operations.contains(operation), action.text("operation") == operation else { return [] }
            var input: [String:ComponentJSON] = ["id":.string("$row.id"),"version":.string("$row.version")]
            if operation == "change" { input["change"] = .string(id) }
            if id == "move" { input["destination"] = .string("$state.destination") }
            return action["input"] == .object(input) ? [action] : []
        }
        guard !self.actions.isEmpty else { return nil }
    }

    /// SwiftUI can ask a disappearing menu for its value after Back or
    /// revocation. Never force-unwrap the cleared review or write through
    /// to a new selection, even on the same account and catalog version.
    func binding(in active: Binding<InboxReview?>) -> Binding<InboxReview> {
        Binding(get:{
            guard let current = active.wrappedValue, current.session == session else { return self }
            return current
        },set:{ next in
            guard active.wrappedValue?.session == session, next.session == session else { return }
            active.wrappedValue = next
        })
    }

    mutating func prepare(_ chosen:ComponentJSON, folders:[ComponentJSON]) {
        guard action == nil, actions.contains(chosen),
              chosen.fieldID != "move" || folders.contains(where: { $0.fieldID == destination && $0.text("role") != "trash" })
        else { return }
        targets = rows.filter { selected.contains($0.fieldID) }
        if !targets.isEmpty { action = chosen }
    }

    func fields(for state: ComponentJSON) -> ComponentJSON {
        switch action?.fieldID {
        case "mark": state.updating("marking",action?["marking"])
        case "move": state.updating("destination",.string(destination))
        default: state
        }
    }

    mutating func take(epoch:UUID, binding:ComponentJSON) -> ComponentJSON? {
        guard self.epoch == epoch, self.binding == binding, !submitted, targets.indices.contains(verified) else { return nil }
        submitted = true
        return targets[verified]
    }

    mutating func acknowledge(_ result:ComponentJSON?) -> Bool {
        guard submitted, targets.indices.contains(verified), result?.text("status") == "verified" else { return false }
        verified += 1
        submitted = false
        return true
    }
}

struct InboxReviewView: View {
    @Binding var review: InboxReview
    let page: ComponentPage
    let folders: [ComponentJSON]
    let pending: Bool
    let submit: () -> Void
    let close: () -> Void

    private var choices: [ComponentJSON] { folders.filter { $0.text("role") != "trash" && !$0.fieldID.isEmpty } }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Button(L10n.text("Back to inbox"),action:close).buttonStyle(.desktopFlat)
            Text(L10n.text("Each message requires separate approval.")).foregroundStyle(.secondary)
            if let action = review.action {
                Text(page.localize(action.fieldName)).desktopUIFont(.headline)
                if action.fieldID == "move", let folder = choices.first(where:{ $0.fieldID == review.destination }) {
                    Label(folder.fieldName,systemImage:"folder")
                }
                ForEach(review.targets.indices,id:\.self) { index in
                    let row = review.targets[index]
                    HStack(alignment:.top) {
                        if index < review.verified {
                            Image(systemName:"checkmark.circle").accessibilityLabel(L10n.text("Verified"))
                        } else { Text("\(index + 1)").monospacedDigit() }
                        summary(row)
                    }
                    if index == review.verified {
                        if pending {
                            ProgressView().controlSize(.small)
                        } else if review.submitted {
                            Text(L10n.text("Stopped. Check Activity before retrying.")).foregroundStyle(DesktopWarning())
                        } else {
                            Button(L10n.text("Review this message"),action:submit).buttonStyle(.desktopFlatProminent)
                        }
                    }
                }
                if review.verified == review.targets.count {
                    Label(L10n.text("Verified"),systemImage:"checkmark.circle")
                }
            } else {
                ForEach(review.rows,id:\.fieldID) { row in
                    Toggle(isOn:Binding(get:{ review.selected.contains(row.fieldID) },set:{ included in
                        if included { review.selected.insert(row.fieldID) }
                        else { review.selected.remove(row.fieldID) }
                    })) { summary(row) }.toggleStyle(.checkbox)
                }
                if review.actions.contains(where: { $0.fieldID == "move" }), !choices.isEmpty {
                    Picker(L10n.text("Move to"),selection:$review.destination) {
                        Text(L10n.text("None")).tag("")
                        ForEach(choices,id:\.fieldID) { folder in Text(folder.fieldName).tag(folder.fieldID) }
                    }.desktopSelectionControl()
                }
                Menu {
                    ForEach(review.actions.indices,id:\.self) { index in
                        let action = review.actions[index]
                        Button(page.localize(action.fieldName)) { review.prepare(action,folders:choices) }
                            .disabled(action.fieldID == "move" && review.destination.isEmpty)
                    }
                } label: {
                    Label(L10n.text("Review selected messages"),systemImage:"checklist")
                }.disabled(review.selected.isEmpty)
            }
        }
    }

    private func summary(_ row:ComponentJSON) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(verbatim:row.text("subject")).desktopUIFont(.headline)
            Text(verbatim:["sender","date","folder"].map(row.text).joined(separator:" · "))
                .desktopUIFont(.callout).foregroundStyle(.secondary)
        }.fixedSize(horizontal:false,vertical:true)
    }
}

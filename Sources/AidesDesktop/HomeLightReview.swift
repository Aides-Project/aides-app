import AidesCore
import Foundation
import SwiftUI

/// Transient evidence for one binding edit. Never restore a check from the
/// resource strings, the host's projection, or a previous editor session.
struct HomeLightReview: Equatable {
    enum State: Equatable {
        case updateHost, readOnlyActivation, invalidTargets, unavailable, selectDevices, unmarked, ready

        var showsSingleLightSetup: Bool { self == .unmarked || self == .ready }
    }

    let state: State
    let targets: [String]
    private let binding: ComponentJSON
    private let resourceBytes: [Data]
    private let account: ComponentJSON?
    private let epoch: UUID
    private let connectionRevision: Int

    init?(binding: ComponentJSON, service: ServiceResourceSelection?, account: ComponentJSON?,
          version: ComponentJSON?, activation: Bool, epoch: UUID, connectionRevision: Int) {
        guard binding.text("kind") == "connector", binding.text("entry") == "homeassistant",
              binding["enabled"] != .bool(false) else { return nil }
        let actions = Set(binding.strings("operations"))
        let control = !actions.isDisjoint(with: ["light", "scene"])
        let resources = binding.strings("resources")
        let marked = resources.contains { $0.contains("@single.") }
        guard control || marked else { return nil }
        self.binding = binding
        self.account = account
        self.epoch = epoch
        self.connectionRevision = connectionRevision
        resourceBytes = resources.map { Data($0.utf8) }
        let listed = Self.markedTargets(resources)
        targets = listed ?? []
        if version != .number(1) { state = .updateHost }
        else if activation && control { state = .readOnlyActivation }
        else if listed == nil { state = .invalidTargets }
        else if !control { return nil }
        else if service?.offersLightControl(account) != true { state = .unavailable }
        else if !actions.isSuperset(of: ["devices", "light"]) { state = .selectDevices }
        else if targets.isEmpty { state = .unmarked }
        else if !binding.flag("enabled") || service?.valid(binding, account: account) != true { state = .invalidTargets }
        else { state = .ready }
    }

    var blocksSave: Bool {
        state == .updateHost || state == .readOnlyActivation || state == .invalidTargets
    }

    /// Extract only explicit single-light declarations. No decision here
    /// depends on the meaning of a room, label, entity ID or spoken alias.
    private static func markedTargets(_ resources: [String]) -> [String]? {
        var result = [String]()
        var marked = Set<String>()
        for row in resources where row.contains("@single.") {
            let fields = row.components(separatedBy: "|")
            guard row.utf8.count <= 512, (2...17).contains(fields.count),
                  validLabel(fields[0]) else { return nil }
            for field in fields.dropFirst() where field.contains("@single.") {
                let pair = field.components(separatedBy: "=")
                guard pair.count == 2, pair[0].wholeMatch(of: /light\.[a-z0-9_]{1,80}/) != nil,
                      marked.insert(pair[0]).inserted else { return nil }
                let parts = pair[1].components(separatedBy: "@")
                guard parts.last == "single.v1", validLabel(parts[0]), parts.count == 2 ||
                        (parts.count == 3 && ["hue.dim", "hue.power", "smartthings.power", "smartthings.dim"].contains(parts[1]))
                else { return nil }
                result.append(fields[0] + " | " + field)
            }
        }
        return result
    }

    private static func validLabel(_ label: String) -> Bool {
        (1...96).contains(label.utf8.count) && label.trimmed == label && label.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || " -_().·".unicodeScalars.contains($0)
        }
    }

    func matches(_ value: ComponentJSON) -> Bool {
        value == binding && value.strings("resources").map { Data($0.utf8) } == resourceBytes
    }

    /// Even a read-only save with control operations needs the new envelope.
    /// Otherwise a host downgraded after catalog loading could accept it as
    /// legacy control permission. A checked review echoes the exact same array.
    func submission(_ value: ComponentJSON, confirmed: Self?) throws -> ComponentJSON {
        guard !blocksSave, matches(value), value["homeLightReview"] == nil,
              confirmed == nil || (state == .ready && confirmed == self),
              let resources = value["resources"] else { throw ComponentActivationError.changed }
        return value.updating("entry", nil).updating("homeLightReview", .object([
            "entry": .string("homeassistant"), "version": .number(1),
            "resources": confirmed == nil ? .array([]) : resources
        ]))
    }
}

struct HomeLightResourceHelp: View {
    var body: some View {
        Text(verbatim: L10n.text("Enter one room per line. Use the exact entity IDs and labels, and keep any existing provider mappings."))
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}

/// Keep wrapped lines together and separate declarations without adding
/// numbering or punctuation to the text people copy into the resource field.
private struct HomeLightDeclarations: View {
    let entries: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(entries.indices, id: \.self) { index in
                if index > 0 { Divider() }
                Text(verbatim: entries[index]).textSelection(.enabled)
            }
        }
    }
}

private struct HomeLightSetup: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: L10n.text("For status only, keep your existing entries. Single-light control is for one independent light, never a group or a strip segment."))
            Text(verbatim: L10n.text("Append @single.v1 to each light you want to control. Keep the exact entity ID, label and any provider mapping."))
            Text(L10n.text("Examples")).desktopUIFont(.caption, weight: .medium)
            HomeLightDeclarations(entries: [
                L10n.text("Study|light.desk=Desk@single.v1"),
                L10n.text("Library|light.nook=Reading@hue.dim@single.v1"),
                L10n.text("Hall|light.wall=Wall@smartthings.power@single.v1")
            ])
            Text(verbatim: L10n.text("In Home Assistant, add the Assist alias aides.single.v1 to the same entity. Keep its existing ID and provider aliases."))
        }
        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}

struct HomeLightConfirmation: View {
    let review: HomeLightReview
    @Binding var confirmed: HomeLightReview?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if review.state.showsSingleLightSetup {
                HomeLightSetup()
            }
            switch review.state {
            case .ready:
                Text(L10n.text("Marked lights")).desktopUIFont(.callout, weight: .medium)
                HomeLightDeclarations(entries: review.targets)
                Toggle(isOn: Binding(get: { confirmed == review }, set: { confirmed = $0 ? review : nil })) {
                    Text(L10n.text("I checked each target above and confirmed it controls just one light."))
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("home-light-single-confirm")
                Text(L10n.text("The host can’t verify physical wiring. Leaving this unchecked saves status access only. Control still requires an enabled device service and the usual operation approval."))
                    .foregroundStyle(DesktopSecondary())
            case .updateHost:
                Text(L10n.text("Update the host to confirm single lights. For read-only access on the older host, turn off light and preset controls and use only entries without single-light markers."))
                    .foregroundStyle(DesktopWarning())
            case .readOnlyActivation:
                Text(L10n.text("Turn off light and preset controls to set up read-only access. Then edit this source in the Area to confirm individual lights."))
                    .foregroundStyle(DesktopWarning())
            case .invalidTargets:
                Text(L10n.text("Check the resource format and selected actions. Use @single.v1 only at the end of an individual light’s entry."))
                    .foregroundStyle(DesktopWarning())
            case .unavailable:
                Text(L10n.text("Light control is unavailable for this connection."))
            case .selectDevices:
                Text(L10n.text("Light control requires both device status and light operations."))
            case .unmarked:
                Text(L10n.text("No individual lights are marked. Lighting remains read-only until you mark and confirm targets."))
            }
        }
        .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
    }
}

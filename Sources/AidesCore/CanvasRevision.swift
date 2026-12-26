import Foundation

/// One explicit instruction to send the selected example to the model pinned
/// by the normal chat route. A snapshot or a running JS state is never part of
/// this request. Only named control values can accompany the source.
public struct CanvasRevisionSelection: Codable, Equatable, Sendable {
    public let source: ArtifactAccess
    public let parameters: [String: ComponentJSON]

    public init(source: ArtifactAccess, parameters: [String: ComponentJSON] = [:]) {
        self.source = source
        self.parameters = parameters
    }
}

extension TurnSelection {
    package var scopedCanvasRevision: CanvasRevisionSelection? {
        guard analysisDocuments == nil, let choice = canvasRevision, choice.source.purpose == .edit, choice.source.reference.revision > 0,
              choice.parameters.count <= CanvasLimits.controlCount, canvasSummary == nil,
              !lookup, documents.isEmpty, approved.isEmpty, approvePreference != true,
              skill == nil, reference == nil, record == nil, approveRecord != true else { return nil }
        return choice
    }
}

/// The anchor identifies the chat, including for an import into an empty
/// chat. The host resolves the actual scope before any read or write.
package struct CanvasRevisionRequest: Codable, Sendable {
    package enum Action: String, Codable, Sendable {
        case save, branch, restore, adopt, importCopy
    }

    package let action: Action
    package let workspaceID: UUID
    package let chatID: UUID
    package let areaID: UUID?
    package let projectID: UUID?
    package let source: ArtifactAccess?
    package let base: ArtifactAccess?
    package let name: String?
    package let parameters: [String: ComponentJSON]
    package let imported: Data?
    package let chinese: Bool

    package init(action: Action, workspaceID: UUID, chatID: UUID, areaID: UUID?, projectID: UUID?,
                 source: ArtifactAccess? = nil, base: ArtifactAccess? = nil, name: String? = nil,
                 parameters: [String: ComponentJSON] = [:], imported: Data? = nil, chinese: Bool) {
        self.action = action
        self.workspaceID = workspaceID
        self.chatID = chatID
        self.areaID = areaID
        self.projectID = projectID
        self.source = source
        self.base = base
        self.name = name
        self.parameters = parameters
        self.imported = imported
        self.chinese = chinese
    }
}

package struct CanvasRevisionOrigin: Codable, Sendable {
    package let parent: ArtifactAccess?
    package init(parent: ArtifactAccess?) { self.parent = parent }
}

extension CanvasDocument {
    package var isIndependentExample: Bool {
        snapshot.basis == .example && snapshot.input == .object([:])
    }

    /// Never merge a client-supplied object into trusted state. The only
    /// permissible overrides are declared, bounded, non-button parameters.
    package func revising(name: String?, parameters: [String: ComponentJSON]) throws -> CanvasDocument {
        guard parameters.count <= work.controls.count, isIndependentExample,
              var values = (savedState ?? work.initialState).objectValue else {
            throw CocoaError(.coderInvalidValue)
        }
        for (key, value) in parameters {
            guard work.controls.contains(where: { $0.id == key && $0.kind != .button }) else {
                throw CocoaError(.coderInvalidValue)
            }
            try work.validate(event: .init(id: key, value: value, sequence: 1), after: 0)
            values[key] = value
        }
        let next = CanvasWork(version: work.version, title: name ?? work.title, purpose: work.purpose,
                              summary: work.summary, interaction: work.interaction, controls: work.controls,
                              initialState: work.initialState, script: work.script, html: work.html, css: work.css,
                              svg: work.svg, drawing: work.drawing, scene: work.scene)
        let result = CanvasDocument(work: next, snapshot: snapshot,
                                    savedState: parameters.isEmpty ? savedState : .object(values))
        try result.validate(validators: .standard)
        return result
    }
}

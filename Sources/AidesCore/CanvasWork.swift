import Foundation

/// A model can propose a work. Only the host can supply its snapshot and bind
/// the resulting document to an authorized artifact revision.
public struct CanvasWork: Codable, Equatable, Sendable {
    public let version: Int
    public let title, purpose, summary, interaction: String
    public let controls: [CanvasControl]
    public let initialState: ComponentJSON
    public let script: String
    public let html, css, svg: String?
    public let drawing, scene: ComponentJSON?

    public init(version: Int = 1, title: String, purpose: String, summary: String, interaction: String,
                controls: [CanvasControl], initialState: ComponentJSON, script: String,
                html: String? = nil, css: String? = nil, svg: String? = nil,
                drawing: ComponentJSON? = nil, scene: ComponentJSON? = nil) {
        self.version = version
        self.title = title
        self.purpose = purpose
        self.summary = summary
        self.interaction = interaction
        self.controls = controls
        self.initialState = initialState
        self.script = script
        self.html = html
        self.css = css
        self.svg = svg
        self.drawing = drawing
        self.scene = scene
    }
}

public struct CanvasControl: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case slider, number, select, tabs, button, toggle
    }
    public let id: String
    public let kind: Kind
    public let label: String
    public let min, max, step: Double?
    public let options: [String]?

    public init(id: String, kind: Kind, label: String, min: Double? = nil,
                max: Double? = nil, step: Double? = nil, options: [String]? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.min = min
        self.max = max
        self.step = step
        self.options = options
    }
}

/// Basis is display metadata. It never authorizes a read. The server must check
/// provenance, scope and expiry again before use, including after re-import.
public struct CanvasSnapshot: Codable, Equatable, Sendable {
    public enum Basis: String, Codable, Sendable { case example, verified }
    public let basis: Basis
    public let scope: String
    public let capturedAt: Date
    public let input: ComponentJSON

    public init(basis: Basis, scope: String, capturedAt: Date, input: ComponentJSON) {
        self.basis = basis
        self.scope = scope
        self.capturedAt = capturedAt
        self.input = input
    }
}

/// Immutable artifact body. Artifact identity, ownership, revision and access
/// restrictions are stored by the host, outside of this portable data.
public struct CanvasDocument: Codable, Equatable, Sendable {
    public let work: CanvasWork
    public let snapshot: CanvasSnapshot
    public let savedState: ComponentJSON?

    public init(work: CanvasWork, snapshot: CanvasSnapshot, savedState: ComponentJSON? = nil) {
        self.work = work
        self.snapshot = snapshot
        self.savedState = savedState
    }
}

public struct CanvasEvent: Codable, Equatable, Sendable {
    public let id: String
    public let value: ComponentJSON
    public let sequence: Int

    public init(id: String, value: ComponentJSON, sequence: Int) {
        self.id = id
        self.value = value
        self.sequence = sequence
    }
}

/// Only these four fields cross into the isolated runner. No host identity,
/// artifact locator, layout source, credentials, or host execution API.
public struct CanvasInvocation: Codable, Equatable, Sendable {
    public let script: String
    public let input, state: ComponentJSON
    public let event: CanvasEvent?

    public init(script: String, input: ComponentJSON, state: ComponentJSON, event: CanvasEvent?) {
        self.script = script
        self.input = input
        self.state = state
        self.event = event
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(script, forKey: .script)
        try values.encode(input, forKey: .input)
        try values.encode(state, forKey: .state)
        // The initial run uses an explicit null, including with plain JSONEncoder.
        try values.encode(event, forKey: .event)
    }
}

/// An untrusted result until validated against the original work and renderers.
public struct CanvasFrame: Codable, Equatable, Sendable {
    public let state: ComponentJSON
    public let drawing, scene: ComponentJSON?

    public init(state: ComponentJSON, drawing: ComponentJSON? = nil, scene: ComponentJSON? = nil) {
        self.state = state
        self.drawing = drawing
        self.scene = scene
    }
}

/// Each format must be validated by its actual parser before use. Never
/// interpret a missing parser as permission to hand source to a browser.
public struct CanvasValidators: Sendable {
    public typealias Layout = @Sendable (CanvasWork) throws -> Void
    public typealias Graphics = @Sendable (ComponentJSON) throws -> Void
    let layout: Layout?
    let drawing, scene: Graphics?

    public init(layout: Layout? = nil, drawing: Graphics? = nil, scene: Graphics? = nil) {
        self.layout = layout
        self.drawing = drawing
        self.scene = scene
    }
}

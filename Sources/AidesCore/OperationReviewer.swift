import Foundation

/// The operation reviewer is configured separately from cloud egress review.
public enum OperationReviewerModel: String, Codable, Sendable, CaseIterable {
    case qwen9B = "qwen3.5-9b-4bit"
    case qwen4B = "qwen3.5-4b-4bit"

    public var name: String {
        switch self {
        case .qwen9B: "Qwen3.5-9B · 4-bit"
        case .qwen4B: "Qwen3.5-4B · 4-bit"
        }
    }
}

public struct OperationReviewerSelection: Codable, Sendable, Equatable {
    public let id: UUID
    public let model: OperationReviewerModel

    public init(model: OperationReviewerModel) {
        id = UUID()
        self.model = model
    }
}

public struct OperationReviewerChange: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case enable, disable }
    public let action: Action
    public let model: OperationReviewerModel?
    public let expectedID: UUID?

    public init(action: Action, model: OperationReviewerModel?, expectedID: UUID?) {
        self.action = action
        self.model = model
        self.expectedID = expectedID
    }
}

public struct OperationReviewerStatus: Codable, Sendable {
    public enum State: String, Codable, Sendable { case disabled, missing, loading, ready, unavailable, insufficientMemory }
    public let selection: OperationReviewerSelection?
    public let state: State
    public let variants: [LocalModelVariant]

    public init(selection: OperationReviewerSelection?, state: State, variants: [LocalModelVariant]) {
        self.selection = selection
        self.state = state
        self.variants = variants
    }
}

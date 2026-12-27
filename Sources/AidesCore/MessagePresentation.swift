import Foundation

/// Wire ceilings. A renderer or a particular source may impose tighter limits.
public enum MessagePresentationLimits {
    public static let maxBytes = 128 * 1_024
    public static let maxBlocks = 64
    public static let maxDepth = 16
    public static let maxTableCells = 10_000
    public static let maxChartPoints = 10_000
    public static let maxFileBytes = 32 * 1_024 * 1_024
    public static let maxDecodedPixels = 16_000_000
    public static let maxRenderMilliseconds = 3_000
}

/// A locator, never a capability. Access is checked against the requesting
/// device, workspace, owner message and source on each use.
public struct ArtifactRef: Codable, Equatable, Sendable {
    public let id: UUID
    public let revision: Int

    public init(id: UUID, revision: Int) {
        self.id = id
        self.revision = revision
    }
}

public struct MessageBlock: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let fallback: String
    public let text: String?
    public let payload: ComponentJSON?
    public let artifact: ArtifactRef?

    public static let supportedKinds: Set<String> = [
        "markdown", "code", "math", "gallery", "table", "mermaid", "file", "citation",
        "plan", "agents", "diff", "command", "tests", "chart", "component", "canvas"
    ]

    // Receipt kinds are rendered from the authenticated progress and
    // operation endpoints only. A message may keep their inert fallback, but
    // never a second source of status, a locator or an executable payload.
    private static let inlineKinds = supportedKinds.subtracting(["plan", "agents", "diff", "command", "tests"])

    public init(id: String, kind: String, fallback: String, text: String? = nil,
                payload: ComponentJSON? = nil, artifact: ArtifactRef? = nil) {
        self.id = id
        self.kind = kind
        self.fallback = fallback
        self.text = text
        self.payload = payload
        self.artifact = artifact
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let kind = try? c.decode(String.self, forKey: .kind)
        // Plain Markdown can serve as its own alternative. Never infer a
        // substitute from a script, locator, raw payload or unknown type.
        let fallback: String
        if kind == "markdown", !c.contains(.fallback) {
            fallback = try c.decode(String.self, forKey: .text)
        } else {
            fallback = try c.decode(String.self, forKey: .fallback)
        }
        if let kind, Self.inlineKinds.contains(kind) {
            do {
                self.init(id: id, kind: kind, fallback: fallback,
                          text: try c.decodeIfPresent(String.self, forKey: .text),
                          payload: try c.decodeIfPresent(ComponentJSON.self, forKey: .payload),
                          artifact: try c.decodeIfPresent(ArtifactRef.self, forKey: .artifact))
                return
            } catch {
                // A local decoding error must not discard adjacent blocks.
            }
        }
        self.init(id: id, kind: "fallback", fallback: fallback)
    }

    fileprivate var hasValidIdentity: Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
        }
    }

    fileprivate func sanitized(budget: inout Int) -> Self {
        guard Self.inlineKinds.contains(kind),
              artifact.map({ $0.revision > 0 }) ?? true,
              payload?.checkBounds(depth: 0, budget: &budget) ?? true else {
            return Self(id: id, kind: "fallback", fallback: fallback)
        }
        return self
    }
}

private extension ComponentJSON {
    // Charge a lower bound first. A tiny in-memory value can repeat a shared
    // subtree many times, so encoding before this check could exhaust memory.
    func checkBounds(depth: Int, budget: inout Int) -> Bool {
        guard depth <= MessagePresentationLimits.maxDepth else { return false }
        budget -= 1
        guard budget >= 0 else { return false }
        switch self {
        case .number(let value): return value.isFinite
        case .string(let value): budget -= value.utf8.count
        case .array(let array):
            for item in array {
                guard item.checkBounds(depth: depth + 1, budget: &budget) else { return false }
            }
        case .object(let object):
            for (key, item) in object {
                budget -= key.utf8.count
                guard budget >= 0, item.checkBounds(depth: depth + 1, budget: &budget) else { return false }
            }
        case .bool, .null: break
        }
        return budget >= 0
    }
}

public struct MessagePresentation: Codable, Equatable, Sendable {
    public let version: Int
    public let revision: Int
    public let blocks: [MessageBlock]

    public init(version: Int = 1, revision: Int = 1, blocks: [MessageBlock]) {
        self.version = version
        self.revision = revision
        self.blocks = blocks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        revision = try c.decode(Int.self, forKey: .revision)
        guard version == 1, revision > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported presentation.")
        }
        var list = try c.nestedUnkeyedContainer(forKey: .blocks)
        var decoded: [MessageBlock] = []
        while !list.isAtEnd {
            guard decoded.count < MessagePresentationLimits.maxBlocks else {
                throw DecodingError.dataCorruptedError(in: list, debugDescription: "Too many blocks.")
            }
            decoded.append(try list.decode(MessageBlock.self))
        }
        blocks = decoded
    }

    /// Structural checks only. Each consumer must still decode and validate its
    /// own payload type and must render unknown kinds as literal fallback text.
    public var validated: Self? {
        guard version == 1, revision > 0,
              (1...MessagePresentationLimits.maxBlocks).contains(blocks.count) else { return nil }
        var ids = Set<String>()
        var bounded: [MessageBlock] = []
        var budget = MessagePresentationLimits.maxBytes
        for block in blocks {
            guard block.hasValidIdentity, ids.insert(block.id).inserted,
                  block.fallback.utf8.count <= MessagePresentationLimits.maxBytes,
                  !block.fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (block.text?.utf8.count ?? 0) <= MessagePresentationLimits.maxBytes else { return nil }
            budget -= block.fallback.utf8.count + (block.text?.utf8.count ?? 0)
            guard budget >= 0 else { return nil }
            bounded.append(block.sanitized(budget: &budget))
            guard budget >= 0 else { return nil }
        }
        let result = Self(version: version, revision: revision, blocks: bounded)
        guard let bytes = try? JSONEncoder().encode(result),
              bytes.count <= MessagePresentationLimits.maxBytes else { return nil }
        return result
    }
}

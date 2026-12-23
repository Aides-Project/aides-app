import AidesCore
import CryptoKit
import Foundation

/// Match the gateway's exact AppleHost.review bytes before allowing a decision.
/// Opaque handles, selected text, device and declared effects all matter.
enum ComponentAppleReview {
    static func accepts(_ response: ComponentJSON, request: ComponentJSON,
                        source: ComponentJSON, input: ComponentJSON,
                        profile: String, operation: String) throws -> Bool {
        guard response.text("status") == "waiting", response["approval"] == request,
              response["executionDevice"] == source["apple"]?["device"],
              let detail = response["review"],
              let route = AppleRoute.resolve(profile: profile, operation: operation), route.callers.contains("view"),
              route.requiresApproval || route.effects.contains("outbound"),
              detail.strings("effects") == route.effects.sorted(),
              let preview = OperationReview(summary: response.text("summary"), detail: detail),
              preview.operation == operation, preview.resources == [source["apple"]?.text("label") ?? ""]
        else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(input)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let arguments = String(decoding: bytes, as: UTF8.self) + "\nSHA-256 " + hash
        return arguments.utf8.elementsEqual(preview.arguments.utf8)
    }
}

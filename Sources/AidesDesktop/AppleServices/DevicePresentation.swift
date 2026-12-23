import AidesCore
import AppKit

/// A single native presenter is owned by the registered Files adapter.
@MainActor
final class DevicePresentation {
    typealias Resolve = @Sendable (URL, DevicePresentationFormat) async throws -> DevicePresentationApp
    let preview = DevicePreviewPanel()
    var session: () -> AppleSession = { AppleDesktopSession.current }
    var resolve: Resolve = { try await DevicePresentationApp.resolve($0, format: $1) }
    var open: (DevicePresentationApp, URL) async throws -> Void = { try await $0.open($1) }
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }

    private func interactive() throws {
        switch session() {
        case .interactive: break
        case .locked: throw AppleFailure.locked
        case .headless: throw AppleFailure.headless
        }
    }

    func present(_ request: AppleServiceRequest, item: AppleFileRoot,
                 metadata: DeviceFileMetadata) async throws -> ComponentJSON {
        let call = request.invocation
        guard let action = FileLocationAction(rawValue: call.operation), call.approver != nil,
              call.mutation, call.profile == "apple.files", call.caller == "view",
              call.input["version"] == .string(metadata.revision) else { throw AppleFailure.invalid }
        try interactive()
        if action == .reveal {
            try await DevicePresentationFile.verify(item, metadata: metadata, content: false)
            try interactive()
            reveal(item.url)
        } else {
            let file = try await DevicePresentationFile.prepare(item, metadata: metadata,
                                                                action: action, expires: request.expires)
            if action == .preview {
                try await preview.show(file, name: item.chain.item.name, grant: item.grant.resource,
                                       expires: request.expires) {
                    try await DevicePresentationFile.verify(item, metadata: metadata, content: true)
                    try self.interactive()
                }
            } else {
                let handler = try await resolve(item.url, file.format)
                try await DevicePresentationFile.verify(item, metadata: metadata, content: true)
                try interactive()
                try await open(handler, item.url)
            }
        }
        // Finder provides no per-window acknowledgment. Report successful
        // submission only, without returning the name or underlying file.
        do {
            try await DevicePresentationFile.verify(item, metadata: metadata, content: action != .reveal)
            try interactive()
        } catch { throw AppleFailure.unknown }
        return .object(["status": .string("ok")])
    }
}

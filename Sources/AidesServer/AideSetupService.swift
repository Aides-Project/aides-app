import AidesCore
import Foundation
import Vapor

#if DEBUG
private final class AideSetupBundle {}
#endif

extension AidesService {
    /// Installation owns the translation. The caller chooses the interface
    /// language but cannot supply a message, ID, or executable template.
    private static let greetings = Task.detached {
        greetingTemplates(resources: interfaceResources())
    }

    static func greetingTemplates(resources: URL?) -> [String: String] {
        let catalog = InterfaceLanguageCatalog(root: resources)
        return Dictionary(uniqueKeysWithValues: catalog.tags.compactMap { tag in
            catalog.text("aide.greeting", tag: tag).map { (tag, $0) }
        })
    }

    private static func interfaceResources() -> URL? {
        let executable = Bundle.main.executableURL
        if let root = BrowserCallbackCopy.resources(for: executable) {
            return root
        }
        // A local SwiftPM build stores the same app resources next to its
        // products. Never look up localization files in a workspace.
        var products: URL?
        if let executable, executable.lastPathComponent == "AidesServer",
           executable.deletingLastPathComponent().lastPathComponent != "Helpers" {
            products = executable.deletingLastPathComponent()
        }
        #if DEBUG
        let tests = Bundle(for: AideSetupBundle.self).bundleURL
        if tests.pathExtension == "xctest" {
            products = tests.deletingLastPathComponent()
        }
        #endif
        return products.flatMap { InterfaceLanguageCatalog.resources(in: $0.appending(component: "Aides_AidesDesktop.bundle")) }
    }

    func createAide(_ request: AideSetup, for session: WorkspaceSession) async throws -> AppState {
        guard session.workspace == request.workspaceID, AideSetup.validName(request.name),
              !request.language.isEmpty, request.language.utf8.count <= 128 else { throw Abort(.badRequest) }
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let messages = await Self.greetings.value
        let template = messages[request.language] ?? messages["en"] ?? "Hi, I’m [[1]], your personal agent!"
        let greeting = template.replacingOccurrences(of: "[[1]]", with: name)
        return try await store.update { state in
            try session.validate(in: state)
            // Concurrent completions and lost responses must converge. Never
            // overwrite the winning name, model, language or first message.
            if state.app.aideChat == nil {
                guard request.expectedRoute.available(in: state.app) else {
                    throw Abort(.conflict, reason: "The model or its connection changed. Choose a model again.")
                }
                state.app.chats.append(.aide(name: name, modelID: request.expectedRoute.modelID, greeting: greeting))
                state.revise()
            }
            return state.chatState(for: session.device)
        }
    }
}

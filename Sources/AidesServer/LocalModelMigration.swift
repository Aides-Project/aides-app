import AidesCore

enum LocalModelMigration {
    static let required = "Choose an MLX model to replace the previous local model."

    static func needsMigration(_ state: ServerState) -> Bool {
        let ids = Set(state.app.models.filter(\.needsMLXReplacement).map(\.id))
        return state.runs.contains {
            !$0.status.isTerminal &&
                $0.modelID.map(ids.contains) == true && ($0.status != .waiting || $0.error != required)
        } || state.app.models.contains {
            $0.needsMLXReplacement && $0.id == state.app.settings.defaultModelID &&
                ($0.contextLength == nil || $0.keepLoaded == nil)
        }
    }

    static func apply(to state: inout ServerState) {
        let ids = Set(state.app.models.filter(\.needsMLXReplacement).map(\.id))
        for index in state.runs.indices {
            let task = state.runs[index]
            guard !task.status.isTerminal,
                  task.modelID.map(ids.contains) == true else { continue }
            state.transitionRun(at: index, to: .waiting)
            state.runs[index].error = required
        }
        if let index = state.app.models.firstIndex(where: {
            $0.needsMLXReplacement && $0.id == state.app.settings.defaultModelID
        }) {
            state.app.models[index].contextLength = state.app.models[index].contextLength ?? 32_768
            state.app.models[index].keepLoaded = state.app.models[index].keepLoaded ?? true
        }
    }
}

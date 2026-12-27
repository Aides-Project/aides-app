import AidesCore

extension StateStore where State == ServerState {
    func bootstrapComponentMembership(registry: ComponentRegistry) throws {
        let state = snapshot()
        if state.components.areaMembers != nil || state.bindings?.isEmpty == false ||
            state.components.pausedAreas != nil || state.components.memberPauses != nil {
            try update { $0.migrateComponentMembership() }
        }
    }
}

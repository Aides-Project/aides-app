/// Only reviewed, compiled-in service adapters can supply transport and operation rules.
/// Packages can select a registered profile but cannot add adapters.
enum EcosystemAdapters {
    static let all: [any ServiceAdapter.Type] = [
        EcoN04.self, EcoN04r.self, EcoN06.self, EcoN07.self,
    ]
}

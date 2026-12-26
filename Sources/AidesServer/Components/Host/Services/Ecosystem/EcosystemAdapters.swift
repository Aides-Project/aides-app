/// Only reviewed, compiled-in service adapters can supply transport and operation rules.
/// Packages can select a registered profile but cannot add adapters.
enum EcosystemAdapters {
    static let all: [any ServiceAdapter.Type] = [
        EcoN01.self, EcoN04.self, EcoN04r.self, EcoN06.self, EcoN07.self, EcoN09.self,
    ]
}

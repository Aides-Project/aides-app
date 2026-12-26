/// Only reviewed, compiled-in service adapters can supply transport and operation rules.
/// Packages can select a registered profile but cannot add adapters.
enum EcosystemAdapters {
    static let all: [any ServiceAdapter.Type] = [
        EcoN01.self,
        EcoN02.self,
        EcoN03.self,
        EcoN03b.self,
        EcoN03c.self,
        EcoN04.self,
        EcoN04r.self,
        EcoN05b.self,
        EcoN06.self,
        EcoN07.self,
        EcoN08.self,
        EcoN09.self,
        EcoN10.self,
        EcoN11.self,
        EcoN12.self,
        EcoN12b.self,
        EcoN13b.self,
        EcoN14b.self,
        EcoN15b.self,
        EcoN15c.self,
        EcoN16.self,
        EcoN17.self,
        EcoN18.self,
        EcoN19.self,
    ]
}

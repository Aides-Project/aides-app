import AidesCore
import Foundation

/// Resolve a native handoff through current page, installation and grant metadata.
/// Neither a component name nor the shape of a result is authority to transfer data.
extension ComponentClient {
    func handoffLink(_ view: ComponentJSON) -> (ComponentJSON, String)? {
        guard UUID(uuidString: view.fieldID) != nil, view["version"]?.intValue != nil,
              let link = bindings.first(where: { $0["id"] == view["connector"] }),
              UUID(uuidString: link.fieldID) != nil,
              let package = installations.first(where: { $0["id"] == view["installation"] }),
              package.canJoinArea, isMember(package),
              let generation = package["generation"]?.stringValue, UUID(uuidString: generation) != nil,
              package["manifest"]?.items("views").first(where: { $0.fieldID == view.text("entry") })?
                .strings("requires") == ["connector:" + link.text("entry")] else { return nil }
        return (link, generation)
    }

    func handoffDevice(_ view: ComponentJSON, _ link: ComponentJSON, profile: String, operation: String) -> UUID? {
        let action = ComponentJSON.object(["operation": .string(operation)])
        guard let op = nativeHostOperation(action, page: view),
              AppleRoute.resolve(op, caller: "view")?.profile == profile,
              link.strings("resources").contains("apple"), let apple = link["apple"],
              apple.text("profile") == profile, apple["revision"] == link["version"],
              !apple.text("label").trimmed.isEmpty, apple.strings("actions").contains(operation)
        else { return nil }
        return UUID(uuidString: apple.text("device"))
    }
}

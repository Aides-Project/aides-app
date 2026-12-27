import AidesCore
import SwiftUI

/// Only an existing same-source route receives a usable destination. The
/// separate-page case carries display names, never a binding or a payload.
enum ComponentNavigationRoute: Equatable {
    case direct(id: String, epoch: UUID)
    case sidebar([String])
    case setup, unverified, offline

    @MainActor
    static func resolve(_ target: String, from source: ComponentJSON, client: ComponentClient,
                        online: Bool, allowsDirect: Bool = true) -> Self {
        guard online else { return .offline }
        guard client.areaEnabled, client.revision != nil, let area = client.area,
              source.text("area") == area.uuidString, !source.fieldID.isEmpty, !target.isEmpty,
              let package = client.installations.first(where: { $0["id"] == source["installation"] }),
              package.canJoinArea, !client.isPaused(package), client.isMember(package)
        else { return .unverified }
        let excluded = Set(client.catalog?.strings("unavailablePages") ?? [])
        guard !excluded.contains(source.fieldID) else { return .unverified }
        switch source.text("kind") {
        case "view":
            guard client.chatViews().contains(source) else { return .unverified }
        case "widget":
            guard (try? client.visibleWidget(matching: source)) != nil else { return .unverified }
        default: return .unverified
        }
        let matches = client.pages("view").filter {
            $0["installation"] == source["installation"] && $0["area"] == source["area"] &&
            $0.text("entry") == target && !$0.fieldID.isEmpty && !excluded.contains($0.fieldID)
        }
        let ids = Set(matches.map(\.fieldID)).subtracting([source.fieldID])
        guard !ids.isEmpty else { return .setup }
        let projected = client.bindings.filter { ids.contains($0.fieldID) }
        guard projected.count == ids.count else { return .unverified }
        if allowsDirect, let id = client.pageDestination(target, from: source),
           id != source.fieldID, matches.contains(where: { $0.fieldID == id && $0["connector"] == source["connector"] }) {
            return .direct(id: id, epoch: client.epoch)
        }
        let names = client.destinations().filter { ids.contains($0.id) }.map(\.name)
        return names.isEmpty ? .setup : .sidebar(names)
    }

    /// Combine adjacent navigation-only rows. Leave mixed, hidden and
    /// accessibility-labelled layouts under the original renderer.
    static func group(_ nodes: [ComponentJSON], at index: Int,
                      visible: (ComponentJSON) -> Bool = { _ in true }) -> [ComponentJSON]? {
        func items(_ node: ComponentJSON) -> [ComponentJSON]? {
            guard node.text("type") == "row", node["visibleWhen"] == nil, node["accessibility"] == nil,
                  visible(node) else { return nil }
            let children = node.items("children")
            guard !children.isEmpty, children.allSatisfy({
                $0.text("type") == "navigation" && $0["visibleWhen"] == nil && $0["accessibility"] == nil
            }) else { return nil }
            return children
        }
        guard nodes.indices.contains(index), var result = items(nodes[index]) else { return nil }
        if index > 0, items(nodes[index - 1]) != nil { return [] }
        for node in nodes.dropFirst(index + 1) {
            guard let more = items(node) else { break }
            result.append(contentsOf: more)
        }
        return result
    }
}

private struct ComponentNavigationKey: EnvironmentKey {
    static let defaultValue: (@MainActor (String) -> ComponentNavigationRoute)? = nil
}

extension EnvironmentValues {
    var componentNavigation: (@MainActor (String) -> ComponentNavigationRoute)? {
        get { self[ComponentNavigationKey.self] }
        set { self[ComponentNavigationKey.self] = newValue }
    }
}

struct ComponentPageNavigation: View {
    let nodes: [ComponentJSON]
    let page: ComponentPage
    let route: @MainActor (String) -> ComponentNavigationRoute
    let navigate: (String) -> Void

    var body: some View {
        let routes = nodes.map { route($0.text("target")) }
        let direct = routes.indices.filter {
            if case .direct = routes[$0] { return true }
            return false
        }
        let separate = routes.flatMap { item -> [String] in
            if case let .sidebar(names) = item { return names }
            return []
        }
        let setup = routes.indices.filter { routes[$0] == .setup }.map { page.localize(nodes[$0].text("title")) }
        VStack(alignment: .leading, spacing: 6) {
            if !direct.isEmpty {
                SettingsActions {
                    ForEach(direct, id: \.self) { index in
                        let target = nodes[index].text("target")
                        Button {
                            guard route(target) == routes[index] else { return }
                            navigate(target)
                        } label: {
                            Label(page.localize(nodes[index].text("title")), systemImage: "arrow.right")
                        }.desktopLink()
                    }
                }
            }
            if !separate.isEmpty {
                hint("sidebar.left", ccText("Open separately in this Area’s sidebar under Pages",
                                             "请在此领域侧栏的「页面」中单独打开"), names: separate)
            }
            if !setup.isEmpty {
                hint("slider.horizontal.3", ccText("Check page access in Area settings → Components",
                                                   "请在领域设置 → 组件中检查页面授权"), names: setup)
            }
            if routes.contains(.offline) {
                Text(L10n.text("Could not reach the workspace host. Check the connection and reload."))
            } else if routes.contains(.unverified) {
                Text(ccText("Page access changed. Reload to check again.", "页面权限已变化，请重新加载后核实。"))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func hint(_ symbol: String, _ message: String, names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(message, systemImage: symbol).foregroundStyle(DesktopSecondary())
            Text(verbatim: names.formatted(.list(type: .and).locale(L10n.locale))).textSelection(.enabled)
        }
        .desktopUIFont(.callout)
        .accessibilityElement(children: .combine)
    }
}

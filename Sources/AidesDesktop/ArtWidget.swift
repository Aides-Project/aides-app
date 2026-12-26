import AidesCore
import SwiftUI

extension ComponentClient {
    func isArtWidget(_ binding: ComponentJSON) -> Bool {
        binding.text("kind") == "widget" && binding.text("entry") == "met" &&
            installations.contains { $0["id"] == binding["installation"] && $0["manifest"]?.fieldID == "art" }
    }

    /// Re-check the frozen grant before both reading and displaying the local list.
    /// The server independently intersects the binding, purpose and dataset grants.
    func canShowArtWidget(_ binding: ComponentJSON, online: Bool, visible: Bool) -> Bool {
        guard online, visible, areaEnabled, project == nil, isArtWidget(binding),
              let current = try? visibleWidget(matching: binding),
              let package = members.first(where: { $0["id"] == current["installation"] }), package.canJoinArea,
              package["manifest"]?.items("widgets").first(where: { $0.fieldID == "met" })?.strings("requires") == ["connector:met"],
              let connector = bindings.first(where: { $0["id"] == current["connector"] }),
              connector.text("entry") == "met", connector["connection"] == nil, connector["resourcePurposes"] == nil,
              connector.strings("operations").contains("saved"),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              let op = package["connectors"]?["met"]?.items("operations").first(where: { $0.fieldID == "saved" }),
              op["connection"] == nil, op.strings("effects") == ["read"], op.strings("availability").contains("widget"),
              let execution = op["execution"], execution.text("adapter") == "storage",
              execution.text("action") == "list", execution.text("slot") == "met",
              execution.text("collection") == "bookmarks" else { return false }
        return true
    }
}

enum ArtWidget {
    /// A restricted or malformed reply cannot revive rows from a prior display grant.
    static func acceptsSnapshot(_ snapshot: ComponentJSON) -> Bool {
        guard snapshot["status"] == nil, let revision = snapshot["revision"]?.intValue, revision >= 0,
              let rows = snapshot["items"]?.arrayValue, rows.count <= 20 else { return false }
        return rows.allSatisfy { $0.text("source") == "met" && !$0.text("objectID").isEmpty }
    }

    /// The widget never executes a service operation, a periodic read or a row action.
    static func accepts(_ page: ComponentJSON) -> Bool {
        let sources = page.items("dataSources"), layout = page.items("layout")
        return page.text("target") == "met" && page["refresh"] == nil && page.items("actions").isEmpty &&
            sources.count == 1 && sources[0].fieldID == "saved" && sources[0].text("operation") == "saved" &&
            sources[0]["input"] == .object(["limit": .number(20), "offset": .number(0),
                                            "sort": .string("fetched"), "descending": .bool(true)]) &&
            layout.count == 2 && layout[0].text("type") == "text" && layout[1].text("type") == "list" &&
            layout[1].text("source") == "saved" && layout[1]["action"] == nil && layout[1].items("children").isEmpty &&
            layout[1].strings("fields") == ["title", "objectID", "fetched", "revision", "permalink", "citation"]
    }
}

/// Only presentation state survives a tick. No records, references, client or operation closures.
struct ArtRotation {
    private(set) var index = 0
    var paused = false
    var list = false

    func advances(count: Int, active: Bool, voiceOver: Bool, reduceMotion: Bool) -> Bool {
        count > 1 && active && !voiceOver && !reduceMotion && !paused && !list
    }

    mutating func advance(count: Int, backward: Bool = false) {
        guard count > 0 else { index = 0; return }
        index = (index + (backward ? count - 1 : 1)) % count
    }

    func visible(_ rows: [ComponentJSON]) -> [ComponentJSON] {
        if list || rows.isEmpty { return rows }
        return [rows[rows.indices.contains(index) ? index : 0]]
    }
}

struct ArtWidgetContent: View {
    let page: ComponentPage
    let rows: [ComponentJSON]
    @ViewState private var rotation = ArtRotation()
    @Environment(\.desktopTypography) private var typography
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let count = rows.count
        let running = rotation.advances(count: count, active: phase == .active,
                                        voiceOver: voiceOver, reduceMotion: reduceMotion)
        VStack(alignment: .leading, spacing: 8) {
            if let notice = page.controls.first, let node = page.controls.last {
                Text(verbatim: page.localize(notice.text("text"))).desktopUIFont(.callout)
                    .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                if count > 1 { toolbar(count) }
                PresentationRows(table: false, title: "",
                    columns: node.strings("fields").map { PageColumn($0, in: node, page: page) },
                    rows: rotation.visible(rows), action: nil, perform: { _ in }, reference: nil,
                    reset: { if $0 != nil { rotation.paused = true } }, editor: { _ in AnyView(EmptyView()) })
                    .desktopUIFont(.body)
                    // Reserve space for two title and three metadata lines. A short
                    // title on the next tick must not move a neighbouring card.
                    .frame(minHeight: 20 + 6.25 * typography.uiSize, alignment: .topLeading)
                    .id(rotation.list ? -1 : rotation.index)
            }
        }
        .environment(\.componentMessages, page.localized ? page.copy : nil)
        .environment(\.locale, L10n.locale)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(page.localize(page.content.text("accessibility")))
        .accessibilityIdentifier("art-saved-works")
        .task(id: running ? count : 0) { [count, _rotation] in
            guard running else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard !Task.isCancelled else { return }
                _rotation.wrappedValue.advance(count: count)
            }
        }
    }

    private func toolbar(_ count: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                if !rotation.list { steps(count) }
                Spacer(minLength: 0)
                modes
            }
            VStack(alignment: .leading, spacing: 4) {
                if !rotation.list { HStack { steps(count) } }
                HStack { modes }
            }
        }
        .buttonStyle(.desktopFlat)
        .labelStyle(.iconOnly)
    }

    @ViewBuilder private func steps(_ count: Int) -> some View {
        control(L10n.text("Previous saved work"), "chevron.left", "previous") {
            rotation.paused = true
            rotation.advance(count: count, backward: true)
        }
        let position = min(rotation.index + 1, count)
        // Keep the layout stable when the position crosses a digit boundary.
        ZStack {
            Text(verbatim: "\(count) / \(count)").hidden().accessibilityHidden(true)
            Text(verbatim: "\(position) / \(count)")
                .accessibilityLabel(L10n.text("Saved work \(position) of \(count)"))
        }.monospacedDigit().desktopUIFont(.callout).fixedSize()
        control(L10n.text("Next saved work"), "chevron.right", "next") {
            rotation.paused = true
            rotation.advance(count: count)
        }
    }

    @ViewBuilder private var modes: some View {
        if !rotation.list && !voiceOver && !reduceMotion {
            control(rotation.paused ? L10n.text("Resume artwork rotation") : L10n.text("Pause artwork rotation"),
                    rotation.paused ? "play.fill" : "pause.fill", "playback") { rotation.paused.toggle() }
        }
        control(rotation.list ? L10n.text("Show one saved work") : L10n.text("Show saved works as a list"),
                rotation.list ? "rectangle" : "list.bullet", "layout") { rotation.list.toggle() }
    }

    private func control(_ title: String, _ symbol: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol) }
            .accessibilityLabel(title).help(title).accessibilityIdentifier("art-" + id)
    }
}

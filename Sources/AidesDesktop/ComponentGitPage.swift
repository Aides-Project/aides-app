import AidesCore
import SwiftUI

struct GitPage {
    private let actions: [String:GitPermission]
    private let allowed: Set<String>
    private let status: ComponentJSON?
    private let sourceID: String?

    init?(definition: ComponentJSON?, grant: ComponentJSON?, view: ComponentJSON,
          page: ComponentPage, data: [String:ComponentJSON]) {
        guard view.text("kind") == "view", view.flag("enabled"),
              let grant, grant.flag("enabled"), grant.text("kind") == "connector",
              grant["id"] == view["connector"], grant["version"] == view["connectorVersion"],
              grant["area"] == view["area"], grant["installation"] == view["installation"],
              GitPermission.repository(definition), let definition else { return nil }
        let allowed = Set(grant.strings("operations"))
        let operations = definition.items("operations")
        var actions = [String:GitPermission]()
        for op in operations { actions[op.fieldID] = GitPermission(op) }
        self.actions = actions
        self.allowed = allowed
        let source = page.sources.first { source in
            let op = source.text("operation")
            return actions[op] == .status && allowed.contains(op)
        }
        sourceID = source?.fieldID
        if let source, let result = data[source.fieldID],
           grant.strings("resources") == [result.text("repository")],
           result["clean"]?.boolValue != nil, result["reason"]?.stringValue != nil,
           result["head"]?.stringValue != nil {
            status = result
        } else { status = nil }
    }

    var head: String? { status?.text("head") }
    var clean: Bool? { status?["clean"]?.boolValue }
    var restriction: String? {
        switch status?.text("reason") {
        case nil, "": nil
        case "detached": L10n.text("Read only. HEAD is detached.")
        case "conflict": L10n.text("Read only. Resolve conflicts in the repository first.")
        case "policy": L10n.text("Read only. The repository requires hooks, signing or other local policies.")
        case "identity": L10n.text("Read only. Configure a name and email in this repository first.")
        default: L10n.text("This repository is read only.")
        }
    }

    func allows(_ action: ComponentJSON) -> Bool {
        let id = action.text("operation")
        guard let permission = actions[id], allowed.contains(id) else { return false }
        switch permission {
        case .stage, .commit: return status != nil && restriction == nil
        default: return true
        }
    }

    /// A blank status in a compact table otherwise looks like an affirmative
    /// staging label. Do not modify the row used by actions.
    func column(_ original: PageColumn, in node: ComponentJSON) -> PageColumn {
        guard let sourceID, node.text("source") == sourceID,
              ["index","worktree"].contains(original.key) else { return original }
        var column = original
        column.emptyText = "—"
        return column
    }

    /// Filter presentation choices only. The server independently revalidates
    /// the entire index at proposal time and again after approval.
    func choices(_ node: ComponentJSON, page: ComponentPage) -> [(String,String)]? {
        guard let sourceID, node.text("source") == sourceID, node.text("type") == "multiselect",
              node.strings("fields") == ["path","label"],
              let action = page.content.items("actions").first(where: {
                  $0["input"]?["paths"] == .string("$state." + node.fieldID)
              }), let op = actions[action.text("operation")], op == .stage || op == .commit else { return nil }
        guard allows(action) else { return [] }
        var seen = Set<String>()
        return ComponentPage.rows(status).compactMap { row in
            let path = row.text("path"), label = row.text("label"), staged = !row.text("index").isEmpty
            guard !path.isEmpty, path != "[sensitive]", !label.isEmpty,
                  op == .commit ? staged : !staged && !row.text("worktree").isEmpty,
                  seen.insert(path).inserted else { return nil }
            return (path,label)
        }
    }

    func refreshed(from prior: GitPage?, page: ComponentPage, fields: ComponentJSON) -> ComponentJSON {
        guard prior?.status != status else { return fields }
        return cleared(page:page,fields:fields,message:false)
    }

    /// Never carry a path selection across an index or HEAD change. Preserve a
    /// draft message until a successful commit. No field names are prescribed.
    func clearSelections(after action: ComponentJSON, output: ComponentJSON,
                         page: ComponentPage, fields: ComponentJSON) -> ComponentJSON {
        let permission = actions[action.text("operation")]
        guard permission == .stage && output.text("status") == "staged" ||
                permission == .commit && output.text("status") == "committed" else { return fields }
        return cleared(page:page,fields:fields,message:permission == .commit)
    }

    private func cleared(page: ComponentPage, fields: ComponentJSON, message: Bool) -> ComponentJSON {
        var next = fields
        for entry in page.content.items("actions") {
            let op = actions[entry.text("operation")]
            guard op == .stage || op == .commit else { continue }
            for field in (message ? ["paths", "path", "message"] : ["paths", "path"]) {
                guard let key = entry["input"]?[field]?.stringValue, key.hasPrefix("$state.") else { continue }
                next = next.updating(String(key.dropFirst(7)), field == "paths" ? .array([]) : .string(""))
            }
        }
        return next
    }
}

struct GitStatusLine: View {
    let git: GitPage
    var body: some View {
        if let clean = git.clean, let head = git.head {
            VStack(alignment:.leading, spacing:6) {
                Label(clean ? L10n.text("Working tree clean") : L10n.text("Uncommitted changes"),
                      systemImage: clean ? "checkmark.circle" : "pencil.circle")
                if head.isEmpty {
                    Text(L10n.text("No commits yet")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                } else {
                    DisclosureGroup(ccText("Current commit", "当前提交")) {
                        NativePanelFact("HEAD", head).textSelection(.enabled)
                    }
                }
                if let reason = git.restriction {
                    Label(reason, systemImage:"lock").foregroundStyle(DesktopSecondary())
                }
            }.fixedSize(horizontal:false,vertical:true)
                .accessibilityIdentifier("git-repository-status")
        }
    }
}

extension ComponentPanel {
    func gitPage(_ page: ComponentPage, data: [String:ComponentJSON]) -> GitPage? {
        guard binding.text("kind") == "view", let grant = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }) else { return nil }
        return GitPage(definition: package["connectors"]?[grant.text("entry")], grant:grant,view:binding,page:page,data:data)
    }
}

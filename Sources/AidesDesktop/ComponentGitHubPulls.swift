import AidesCore
import SwiftUI

/// Visibility only. The host checks the binding, target and approval again on each invocation.
struct GitHubPulls {
    let independent: Bool
    let canInspect: Bool
    let canPost: Bool

    private init(page: ComponentPage, operations: Set<String>, available: Set<String>?) {
        independent = ComponentMessages.githubInspection(page.content)
        let effective = operations.intersection(available ?? operations)
        let checks = effective.contains("checks")
        let comments = effective.contains("comments")
        // Only a host advertising the split-read projection can handle one
        // branch or revalidate the new post operation's head commit.
        let reads = independent && available != nil ? checks || comments : checks && comments
        canInspect = reads && effective.contains("inspect")
            && page.action("inspect")?.text("operation") == "inspect"
        canPost = (!independent || available != nil) && effective.contains("post")
            && page.action("post")?.text("operation") == "post"
    }

    private static func matches(_ definition: ComponentJSON?) -> Bool {
        definition?.items("connections").contains {
            $0.fieldID == "account" && $0.text("origin") == "https://api.github.com"
        } == true
    }

    init?(page: ComponentPage, package: ComponentJSON, view: ComponentJSON, grant: ComponentJSON?) {
        guard package["manifest"]?.fieldID == "github", view.text("kind") == "view",
              view.text("entry") == "pulls" else { return nil }
        guard view.flag("enabled"), !package.fieldID.isEmpty, view.text("installation") == package.fieldID,
              let grant, grant.flag("enabled"), grant.text("kind") == "connector",
              grant.text("entry") == "repository", grant.text("installation") == package.fieldID,
              let version = view["connectorVersion"]?.intValue, grant["version"]?.intValue == version,
              grant.fieldID == view.text("connector"), !grant.fieldID.isEmpty,
              !view.text("area").isEmpty, grant["area"] == view["area"],
              let repo = view["configuration"]?["resource"]?.stringValue, grant.strings("resources").contains(repo),
              Self.matches(package["connectors"]?["repository"]) else {
            self.init(page:page,operations:[],available:[])
            return
        }
        // Old servers omit availableOperations. An explicitly empty projection
        // means no usable operations, even when a saved grant still includes them.
        let available = grant["availableOperations"].map { _ in Set(grant.strings("availableOperations")) }
        self.init(page:page,operations:Set(grant.strings("operations")),available:available)
    }

    func allows(_ id: String) -> Bool {
        switch id {
        case "inspect": canInspect
        case "post": canPost
        default: false
        }
    }

    func shows(_ node: ComponentJSON) -> Bool {
        if node.text("type") == "input" && node.fieldID == "body" { return canPost }
        return node["action"] == nil || allows(node.text("action"))
    }

    static func preview(page: ComponentPage, entry: String, files: [String:Data], fixture: ComponentJSON?) -> Self? {
        func read(_ path: String) -> ComponentJSON? {
            guard let data = files[path] else { return nil }
            return try? ComponentJSONDocument.decode(data,path:path)
        }
        guard let manifest = read("component.json"), manifest.fieldID == "github",
              manifest.items("views").contains(where: { $0.fieldID == "pulls" && $0.text("entry") == entry }),
              let connector = manifest.items("connectors").first(where: { $0.fieldID == "repository" }),
              matches(read(connector.text("entry"))) else { return nil }
        let operations = fixture?["operations"] == nil ? ["inspect","comments","checks"] : fixture?.strings("operations") ?? []
        return Self(page:page,operations:Set(operations),available:Set(operations))
    }
}

extension ComponentPanel {
    func githubPulls(_ page: ComponentPage) -> GitHubPulls? {
        guard binding.text("entry") == "pulls",
              let package = client.installations.first(where:{ $0.fieldID == binding.text("installation") }) else { return nil }
        let grant = client.bindings.contains(binding) && !client.pagePresentation(binding).needsReview
            ? client.bindings.first { $0.fieldID == binding.text("connector") } : nil
        return GitHubPulls(page:page,package:package,view:binding,grant:grant)
    }
}

/// Keep provider strings separate from the finite set of localized status labels.
/// In particular, a real comment reading "denied" must still read "denied".
struct GitHubPullSection: Identifiable {
    enum Kind: String, CaseIterable { case checks, comments }
    let id: Kind
    let title: String
    let notice: String?
    let warning: Bool
    let rows: [ComponentJSON]

    init(_ kind: Kind, result: ComponentJSON, copy: ComponentCopy) {
        id = kind
        let item = kind == .checks ? "Check" : "Comment"
        let group = item + "s"
        title = copy.message("ui.kind." + group) ?? (kind == .checks
            ? L10n.text("Checks", id: "component.github.checks", language: copy.controlLanguage)
            : L10n.text("Comments", id: "component.github.comments", language: copy.controlLanguage))
        let items = ComponentPage.rows(result)
        rows = items.filter { $0.text("kind") == item }
        let statusRow = items.first { $0.text("kind") == group && $0.text("name").isEmpty }
        let code = result[kind.rawValue + "Status"]?.stringValue ?? statusRow?.text("detail")
        if code == "ok" && !rows.isEmpty {
            notice = nil
            warning = false
        } else {
            let known = code.flatMap { value in
                value != "listPartial" && ComponentMessages.githubLabels["status"]?.contains(value) == true ? value : nil
            }
            notice = copy.message("ui.status." + (known ?? "failed")) ?? L10n.text("Operation unavailable.", language: copy.controlLanguage)
            warning = known != "empty" && known != "forkEmpty"
        }
    }
}

struct GitHubInspectionResult: View {
    let result: ComponentJSON
    let copy: ComponentCopy

    var body: some View {
        ForEach(GitHubPullSection.Kind.allCases, id: \.self) { kind in
            let section = GitHubPullSection(kind, result:result, copy:copy)
            VStack(alignment:.leading,spacing:8) {
                Text(verbatim:section.title).desktopUIFont(.headline)
                if let notice = section.notice {
                    if section.warning {
                        Label(notice, systemImage:"exclamationmark.triangle").foregroundStyle(DesktopWarning())
                    } else {
                        Text(verbatim:notice).foregroundStyle(DesktopSecondary())
                    }
                }
                ForEach(section.rows.indices,id:\.self) { index in
                    let row = section.rows[index]
                    if index > 0 { Divider() }
                    Text(verbatim:row.text("name")).desktopUIFont(.callout,weight:.medium)
                        .foregroundStyle(DesktopSecondary()).textSelection(.enabled)
                    SelectionText(row.text("detail"),style:kind == .comments ? .content : .body)
                }
            }
            .fixedSize(horizontal:false,vertical:true)
            .padding(12).frame(maxWidth:.infinity,alignment:.leading)
            .background(.primary.opacity(0.04),in:RoundedRectangle(cornerRadius:10))
            .accessibilityElement(children:.contain)
            .accessibilityIdentifier("github-" + kind.rawValue)
        }
    }
}

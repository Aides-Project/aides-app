import AidesCore
import SwiftUI

/// The CLI has a separate root. It cannot restore a connection, request live data
/// or dispatch operations, including when the CLI passed an invalid file.
struct ComponentPreview: View {
    static let requested = CommandLine.arguments.contains("--component-preview")

    /// A developer preview uses the same pure projection and exact outer frame
    /// as the gallery. A supplied fixture is an alternative input, never merged
    /// with the sample, even when it is empty or the projection fails.
    struct Widget {
        let component: String
        let entry: String
        let page: ComponentPage

        func sample(size: WidgetGridSize, state: WidgetFaceState) -> WidgetFaceModel {
            let message = state == .empty ? page.emptyMessage : state == .error ? page.errorMessage : nil
            return .sample(title: page.title, size: size, component: component, entry: entry,
                           template: page.content, copy: page.copy, state: state, message: message)
        }
    }

    struct Card: View {
        let model: WidgetFaceModel
        @Environment(\.displayScale) private var scale

        var body: some View {
            let frame = WidgetGridGeometry(width: 384, scale: scale).size(for: model.size)
            WidgetFace(model: model).frame(width: frame.width, height: frame.height)
        }
    }

    struct Fixture {
        let page: ComponentPage
        let data: [String: ComponentJSON]
        let mode: String
        private(set) var widget: WidgetFaceModel?
        private let systemMetrics: Bool
        private(set) var driveLabels: DriveSourceLabels?
        private(set) var webDAVOperations: Set<String> = []
        private(set) var cloudflareOperations: Set<String>?
        private(set) var github: GitHubPulls?
        var displayData: [String: ComponentJSON] {
            systemMetrics ? SystemMetricDisplay.values(data, page: page) : data
        }

        init(arguments: [String]) throws {
            func option(_ flag: String) -> String? {
                guard let i = arguments.firstIndex(of: flag), arguments.indices.contains(i + 1) else { return nil }
                return arguments[i + 1]
            }
            func read(_ path: String) throws -> ComponentJSON {
                let bytes = try LocalImport.read(URL(fileURLWithPath: path), limit: 524_288)
                return try ComponentJSONDocument.decode(bytes, path: path)
            }
            guard let path = option("--component-preview") else { throw ComponentPage.Invalid.unsupported }
            mode = option("--state") ?? "normal"
            guard ["normal", "empty", "error", "denied"].contains(mode),
                  let state = WidgetFaceState(rawValue: mode) else { throw ComponentPage.Invalid.unsupported }
            let source = URL(fileURLWithPath: path).standardizedFileURL
            var root = source.deletingLastPathComponent()
            for _ in 0..<7 {
                if ["views", "widgets"].contains(root.lastPathComponent) { break }
                root.deleteLastPathComponent()
            }
            let isWidget = root.lastPathComponent == "widgets"
            let override = option("--widget-size").flatMap(WidgetGridSize.init(rawValue:))
            if arguments.contains("--widget-size") {
                guard isWidget, override != nil, arguments.filter({ $0 == "--widget-size" }).count == 1
                else { throw ComponentPage.Invalid.unsupported }
            }
            let content = try read(path)
            var component = ""
            var widgetID = source.deletingPathExtension().lastPathComponent
            if mode == "normal", let fixture = option("--fixture") {
                data = try read(fixture).objectValue ?? [:]
            } else { data = [:] }
            var tables = [String:ComponentJSON]()
            var metrics = false
            if NativePresentation.localized(content) {
                guard ["views","widgets"].contains(root.lastPathComponent) else { throw ComponentPage.Invalid.unsupported }
                let folder = root.deletingLastPathComponent()
                let files = try LocalImport(at: folder).files
                let entry = source.pathComponents.dropFirst(folder.pathComponents.count).joined(separator: "/")
                if isWidget || content["widgetPresentation"] != nil {
                    // Only use samples from the declared page that passed package
                    // preflight, including its host version and locale checks.
                    guard isWidget, let bytes = files["component.json"], let checked = files[entry],
                          try ComponentJSONDocument.decode(checked, path: entry) == content else {
                        throw ComponentPage.Invalid.unsupported
                    }
                    let manifest = try ComponentJSONDocument.decode(bytes, path: "component.json")
                    let matches = manifest.items("widgets").filter { $0.text("entry") == entry }
                    guard matches.count == 1 else { throw ComponentPage.Invalid.unsupported }
                    component = manifest.fieldID
                    widgetID = matches[0].fieldID
                }
                metrics = SystemMetricDisplay.preview(content, entry: entry, files: files)
                if let connector = StoragePreviewConnector(entry:entry,files:files) {
                    driveLabels = DriveSourceLabels(id:connector.id,definition:connector.definition,caller:connector.caller)
                    webDAVOperations = WebDAVDisplay.operations(connector.definition,caller:connector.caller)
                }
                cloudflareOperations = CloudflareBinding.preview(entry:entry,files:files)
                for (name,bytes) in files where name.hasPrefix("locales/") {
                    guard name.hasSuffix(".json") else { throw ComponentPage.Invalid.unsupported }
                    tables[String(name.dropFirst(8).dropLast(5))] = try ComponentJSONDocument.decode(bytes,path:name)
                }
                page = try ComponentPage(content, tables: tables, preferences: option("--component-language").map { [$0] })
                github = GitHubPulls.preview(page:page,entry:entry,files:files,fixture:data["githubPreview"])
            } else {
                page = try ComponentPage(content, preferences: option("--component-language").map { [$0] })
            }
            systemMetrics = metrics
            if isWidget {
                let size = override ?? WidgetGridSize(rawValue: content.text("size")) ?? .medium
                if state == .normal, option("--fixture") != nil {
                    let projection = WidgetLiveProjection(page: page, data: displayData,
                        fields: content["state"] ?? .object([:]), driveLabels: driveLabels,
                        webDAVOperations: webDAVOperations, cloudflareOperations: cloudflareOperations)
                    widget = projection.model(title: page.title, size: size, presentation: try WidgetPresentation.parse(content))
                } else {
                    widget = Widget(component: component, entry: widgetID, page: page).sample(size: size, state: state)
                }
            }
        }
    }

    private let fixture: Fixture?
    @ViewState private var state: ComponentJSON = .object([:])
    @ViewState private var lastAction = ""

    init(arguments: [String] = CommandLine.arguments) {
        fixture = try? Fixture(arguments: arguments)
        _state = ViewState(initialValue: fixture?.page.content["state"] ?? .object([:]))
    }

    var body: some View {
        ScrollView { previewContent }.frame(minWidth: 480, minHeight: 350)
    }

    var previewContent: some View {
        Group {
            VStack(alignment: .leading, spacing: 16) {
                Label(ccText("Offline component preview", "离线组件预览"), systemImage: "rectangle.on.rectangle")
                    .foregroundStyle(DesktopSecondary())
                if let fixture, let model = fixture.widget {
                    Card(model: model)
                        .environment(\.layoutDirection, fixture.page.copy.direction)
                } else if let fixture {
                    Text(fixture.page.title).desktopUIFont(.title2, weight: .semibold)
                    switch fixture.mode {
                    case "denied": Text(L10n.text("Access denied."))
                    case "error": Text(fixture.page.errorMessage ?? L10n.text("Could not load data."))
                    default:
                        if fixture.mode == "empty" || fixture.page.primaryListEmpty(data:fixture.displayData, fields:state) {
                            Text(fixture.page.emptyMessage ?? L10n.text("No results"))
                        } else if fixture.data.isEmpty && !fixture.page.sources.isEmpty {
                            Text(ccText("No sample data supplied.", "未提供示例数据。")).foregroundStyle(DesktopSecondary())
                        }
                        let inspection = lastAction == "inspect" && fixture.github?.canInspect == true
                            ? fixture.data["githubPreview"]?["inspect"] : nil
                        if fixture.github?.independent == true, fixture.data["pulls"]?.flag("partial") == true,
                           let message = fixture.page.copy.message("ui.status.listPartial") {
                            Text(verbatim:message).foregroundStyle(DesktopWarning())
                        }
                        ComponentRenderer(page: fixture.page, data: fixture.displayData, state: $state,
                            result:inspection, resultAction:inspection == nil ? nil : "inspect",
                            perform: { id, _ in lastAction = id }, navigate: { lastAction = $0 }, preview:true,
                            github:fixture.github, driveLabels:fixture.driveLabels,
                            webDAVOperations:fixture.webDAVOperations,cloudflareOperations:fixture.cloudflareOperations)
                        if !lastAction.isEmpty {
                            DisclosureGroup(ccText("Last preview action", "上次预览操作")) {
                                Text(verbatim: lastAction).desktopCodeFont().textSelection(.enabled)
                            }
                        }
                    }
                } else { Text(L10n.text("Unsupported component page.")) }
            }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

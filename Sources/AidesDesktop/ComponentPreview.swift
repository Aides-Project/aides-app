import AidesCore
import SwiftUI

/// The CLI has a separate root. It cannot restore a connection, request live data
/// or dispatch operations, including when the CLI passed an invalid file.
struct ComponentPreview: View {
    static let requested = CommandLine.arguments.contains("--component-preview")

    struct Fixture {
        let page: ComponentPage
        let data: [String: ComponentJSON]
        let mode: String

        init(arguments: [String]) throws {
            func option(_ flag: String) -> String? {
                guard let i = arguments.firstIndex(of: flag), arguments.indices.contains(i + 1) else { return nil }
                return arguments[i + 1]
            }
            func read(_ path: String) throws -> ComponentJSON {
                let bytes = try LocalImport.read(URL(fileURLWithPath: path), limit: 524_288)
                return try JSONDecoder().decode(ComponentJSON.self, from: bytes)
            }
            guard let path = option("--component-preview") else { throw ComponentPage.Invalid.unsupported }
            mode = option("--state") ?? "normal"
            guard ["normal", "empty", "error", "denied"].contains(mode) else { throw ComponentPage.Invalid.unsupported }
            page = try ComponentPage(read(path))
            if mode == "normal", let fixture = option("--fixture") {
                data = try read(fixture).objectValue ?? [:]
            } else { data = [:] }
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
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(L10n.text("Component preview · Offline"), systemImage: "rectangle.on.rectangle").foregroundStyle(.secondary)
                if let fixture {
                    Text(fixture.page.title).font(.title)
                    switch fixture.mode {
                    case "denied": Text(L10n.text("Access denied."))
                    case "error": Text(fixture.page.content["errorState"]?.stringValue ?? L10n.text("Could not load data."))
                    default:
                        if fixture.mode == "empty" || (fixture.data.isEmpty && !fixture.page.sources.isEmpty) {
                            Text(fixture.page.content["emptyState"]?.stringValue ?? L10n.text("No results"))
                        }
                        ComponentRenderer(page: fixture.page, data: fixture.data, state: $state,
                            perform: { id, _ in lastAction = id }, navigate: { lastAction = $0 })
                        if !lastAction.isEmpty { Text(lastAction).foregroundStyle(.secondary) }
                    }
                } else { Text(L10n.text("Unsupported component page.")) }
            }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(minWidth: 480, minHeight: 350)
    }
}

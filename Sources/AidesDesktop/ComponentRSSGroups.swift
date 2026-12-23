import AidesCore
import SwiftUI

/// Group names are local reading preferences. Load them only when explicitly
/// browsing subscriptions, through each view's own Dataset permission.
@MainActor
struct RSSGroupIndex {
    struct Entry: Identifiable {
        let binding: ComponentJSON
        let source: String
        let group: String
        var id: String { binding.fieldID }
    }

    let epoch: UUID
    let entries: [Entry]

    static func candidates(_ client: ComponentClient, from page: ComponentJSON) -> [ComponentJSON] {
        client.pages("view").filter { view in
            guard page["installation"] == view["installation"], page["entry"] == view["entry"],
                  let link = client.rssConnector(for:view), RSSBinding.source(link) != nil,
                  link.strings("operations").contains("feeds"),
                  link["slots"]?["reading"]?.strings("permissions").contains("read") == true else { return false }
            return true
        }
    }

    static func load(_ client:ComponentClient, from current:ComponentJSON) async throws -> Self {
        let epoch = client.epoch
        let pages = candidates(client,from:current)
        guard pages.contains(current), let item = client.installations.first(where:{ $0["id"] == current["installation"] })
        else { throw CancellationError() }
        let response = try await client.pageRequest("page",binding:current)
        let page = try ComponentPage(response["page"] ?? .null,tables:item["locales"]?.objectValue ?? [:],
                                     preferences:client.componentPreferences)
        var entries = [Entry]()
        for view in pages {
            let reader = try RSSReader(client:client,binding:view,page:page)
            guard reader.allowed.contains("feeds") else { continue }
            let result = try await client.pageRequest("invoke",binding:view,fields:[
                "operation":.string("feeds"),"source":.string("feeds"),"readOnly":.bool(true),
                "requestID":.string(UUID().uuidString),"input":.object([
                    "filter":.object(["source":.string(reader.source)]),"limit":.number(1)])])
            guard result.text("status") == "ok", let data = result["data"], let rows = data["items"]?.arrayValue,
                  rows.count <= 1, data["total"]?.intValue == rows.count, data["partial"] == .bool(false),
                  rows.allSatisfy({ $0.text("source") == reader.source && $0["group"]?.stringValue != nil &&
                      $0.text("group").count <= 80 && ComponentContentText.safe($0.text("group"),multiline:false) })
            else { throw ServerError.invalidResponse }
            entries.append(.init(binding:view,source:reader.source,group:rows.first?.text("group").trimmed ?? ""))
        }
        guard epoch == client.epoch, candidates(client,from:current) == pages else { throw CancellationError() }
        return Self(epoch:epoch,entries:entries)
    }

    func valid(_ entry: Entry, in client:ComponentClient, from current:ComponentJSON) -> Bool {
        epoch == client.epoch && entries.contains(where: { $0.binding == entry.binding && $0.source == entry.source }) &&
            Self.candidates(client,from:current).contains(entry.binding) && client.bindings.contains(current)
    }
}

struct RSSGroups: View {
    let client: ComponentClient
    let current: ComponentJSON
    let open: (String) -> Void
    @ViewState private var presented = false
    @ViewState private var index: RSSGroupIndex?
    @ViewState private var failed = false

    var body: some View {
        let choices = RSSGroupIndex.candidates(client,from:current)
        if choices.count > 1 && choices.contains(current) {
            Button { presented = true } label: {
                Label(L10n.text("Subscriptions by group"),systemImage:"folder")
            }.accessibilityIdentifier("rss-groups")
            .popover(isPresented:$presented) {
                VStack(alignment:.leading,spacing:12) {
                    Text(L10n.text("Subscriptions by group")).desktopUIFont(.headline)
                    if failed { Text(L10n.text("Could not load data.")).foregroundStyle(DesktopWarning()) }
                    else if let index, index.epoch == client.epoch {
                        let groups = Dictionary(grouping:index.entries,by:\.group)
                        ScrollView {
                            VStack(alignment:.leading,spacing:10) {
                                ForEach(groups.keys.sorted(),id:\.self) { name in
                                    Text(verbatim:name.isEmpty ? L10n.text("Ungrouped feeds") : name)
                                        .desktopUIFont(.headline).foregroundStyle(.secondary)
                                    ForEach(groups[name] ?? []) { entry in
                                        Button {
                                            presented = false
                                            Task {
                                                await client.refresh()
                                                if index.valid(entry,in:client,from:current) { open(entry.id) }
                                            }
                                        } label: {
                                            Text(verbatim:entry.source).multilineTextAlignment(.leading)
                                                .fixedSize(horizontal:false,vertical:true)
                                        }.buttonStyle(.link).disabled(entry.binding == current)
                                    }
                                }
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        }
                    } else { ProgressView().controlSize(.small) }
                }
                .frame(width:330,height:275,alignment:.topLeading).padding(16)
                .task {
                    index = nil
                    failed = false
                    do { index = try await RSSGroupIndex.load(client,from:current) }
                    catch { if !Task.isCancelled { failed = true } }
                }
                .onDisappear { index = nil }
            }
        }
    }
}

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
    var body: some View {
        let choices = RSSGroupIndex.candidates(client, from: current)
        if choices.count > 1 && choices.contains(current) {
            Button { presented = true } label: {
                Label(L10n.text("Subscriptions by group"), systemImage: "folder")
            }
            .buttonStyle(.desktopFlat)
            .accessibilityIdentifier("rss-groups")
            .desktopPopover(isPresented: $presented, width: 360) {
                RSSGroupPicker(client: client, current: current) { id in
                    guard presented else { return }
                    presented = false
                    open(id)
                }
            }
            .onChange(of: client.epoch) { presented = false }
            .onChange(of: current) { presented = false }
        }
    }
}

private struct RSSGroupPicker: View {
    let client: ComponentClient
    let current: ComponentJSON
    let open: (String) -> Void
    @ViewState private var load = UUID()
    @ViewState private var index: RSSGroupIndex?
    @ViewState private var failed = false
    @ViewState private var selection: RSSGroupIndex.Entry?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Subscriptions by group")).desktopUIFont(.headline)
            if failed {
                Text(L10n.text("Could not load data.")).foregroundStyle(DesktopWarning())
                Button(L10n.text("Retry")) { failed = false; load = UUID() }
                    .buttonStyle(.desktopFlat)
            } else if let index, index.epoch == client.epoch {
                let groups = Dictionary(grouping: index.entries, by: \.group)
                ForEach(groups.keys.sorted(), id: \.self) { name in
                    Text(verbatim: name.isEmpty ? L10n.text("Ungrouped feeds") : name)
                        .desktopUIFont(.headline).foregroundStyle(DesktopSecondary())
                    ForEach(groups[name] ?? []) { entry in
                        Button {
                            guard selection == nil else { return }
                            selection = entry
                        } label: {
                            HStack(alignment: .firstTextBaseline) {
                                Text(verbatim: entry.source).fixedSize(horizontal: false, vertical: true)
                                if entry.binding == current { Image(systemName: "checkmark").accessibilityHidden(true) }
                                if selection?.id == entry.id { ProgressView().controlSize(.small) }
                            }
                        }
                        .desktopLink()
                        .disabled(selection != nil || entry.binding == current)
                        .accessibilityAddTraits(entry.binding == current ? .isSelected : [])
                    }
                }
            } else { ProgressView().controlSize(.small) }
        }
        .task(id: load) {
            index = nil
            do {
                let result = try await RSSGroupIndex.load(client, from: current)
                try Task.checkCancellation()
                guard !result.entries.isEmpty else { throw ServerError.invalidResponse }
                index = result
            } catch { if !Task.isCancelled { failed = true } }
        }
        .task(id: selection?.id) {
            guard let selection, let index else { return }
            await client.refresh()
            guard !Task.isCancelled else { return }
            if !client.busy, index.valid(selection, in: client, from: current) {
                open(selection.id)
            } else {
                self.selection = nil
                failed = true
            }
        }
    }
}

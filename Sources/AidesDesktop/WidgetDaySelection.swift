import AidesCore
import Foundation

/// A remaining-items widget can point to today's list. The date is the
/// record's civil date, which can differ from both client and host clocks.
/// Carry only a routing key between pages, never a widget's row or form.
struct WidgetDaySelection {
    let source: ComponentJSON
    let view: ComponentJSON
    let epoch: UUID
    let id: String
    let dayKey: String

    static func supports(_ page: ComponentJSON) -> Bool {
        guard page.items("actions").isEmpty, !page.text("target").isEmpty,
              page.items("layout").count == 1, let node = page.items("layout").first,
              ["list","table"].contains(node.text("type")), node.text("source") == "remaining",
              node.items("children").isEmpty, page.items("dataSources").count == 1,
              let source = page.items("dataSources").first else { return false }
        return source.fieldID == "remaining" && source["input"]?["section"] == .string("remaining")
    }

    private static func unique(_ id: String, in response: ComponentJSON) -> ComponentJSON? {
        guard !id.isEmpty, !response.flag("partial"), let rows = response["items"]?.arrayValue,
              let index = rows.firstIndex(where: { $0.fieldID == id }), index < 500,
              !rows.dropFirst(index + 1).contains(where: { $0.fieldID == id }) else { return nil }
        let row = rows[index]
        guard row.text("date").wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              row.text("dayKey") == id + "." + row.text("date"),
              (row["remaining"]?.intValue ?? 0) > 0 else { return nil }
        return row
    }

    @MainActor
    private static func destination(_ target: String, widget: ComponentJSON, client: ComponentClient) -> ComponentJSON? {
        guard client.areaEnabled, client.project == nil, widget.text("kind") == "widget",
              !widget.text("connector").isEmpty, (try? client.visibleWidget(matching:widget)) != nil,
              client.members.contains(where: { $0.fieldID == widget.text("installation") && !$0.flag("invalid") }),
              let id = client.pageDestination(target,from:widget) else { return nil }
        return client.pages("view").first { $0.fieldID == id }
    }

    /// Revalidate the originating grant on the server before navigating.
    /// The destination will separately load its own sources under its own version.
    @MainActor
    static func open(_ row: ComponentJSON, in response: ComponentJSON, widget: ComponentJSON,
                     target: String, client: ComponentClient) async throws -> Self? {
        guard unique(row.fieldID,in:response) == row,
              let view = destination(target,widget:widget,client:client) else { return nil }
        let page = try await client.pageRequest("page",binding:widget)
        guard let content = page["page"], supports(content), content.text("target") == target,
              destination(target,widget:widget,client:client) == view else { return nil }
        return Self(source:widget,view:view,epoch:client.epoch,id:row.fieldID,dayKey:row.text("dayKey"))
    }

    @MainActor
    func matches(_ batch: PageReadBatch, page: ComponentPage, client: ComponentClient) -> Bool {
        guard epoch == client.epoch, Self.destination(view.text("entry"),widget:source,client:client) == view,
              batch.failures.isEmpty,
              page.sources.contains(where: { $0.fieldID == "today" && $0["input"]?["section"] == .string("today") }),
              page.controls.filter({ ["list","table"].contains($0.text("type")) && $0.text("source") == "today" }).count == 1,
              let result = batch.data["today"], let revision = result["revision"]?.intValue,
              batch.data.values.allSatisfy({ $0["revision"] == nil || $0["revision"]?.intValue == revision }),
              let row = Self.unique(id,in:result) else { return false }
        return row.text("dayKey") == dayKey && row.text("state") == "active"
    }
}

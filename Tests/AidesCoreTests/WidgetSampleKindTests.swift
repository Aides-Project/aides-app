import AidesCore
import Testing

struct WidgetSampleKindTests {
    private func page(fields: [String], operation: String) -> ComponentJSON {
        let content = ComponentJSON.object(["type": .string("list"), "fields": .array(fields.map(ComponentJSON.string))])
        let row = ComponentJSON.object(["type": .string("row"), "children": .array([content])])
        return .object(["dataSources": .array([.object(["operation": .string(operation)])]),
                        "layout": .array([row]), "title": .string("Calendar"), "target": .string("calendar")])
    }

    @Test func classificationDependsOnPresentationNotIdentity() {
        for (fields, operation, expected): ([String], String, WidgetSampleKind) in [
            (["time", "date", "allDay"], "agenda", .events),
            (["start", "end", "allDay"], "events", .events),
            (["count", "stale", "updated"], "pending", .pending),
            (["sum", "total"], "summary", .net),
            (["requests", "errors"], "traffic", .requests),
            (["hitRate"], "traffic", .hitRate),
            ([], "forecast", .weather),
            (["title", "date"], "cached", .entries),
            ([], "unknown", .entries)
        ] {
            #expect(WidgetSampleKind.derive(page: page(fields: fields, operation: operation)) == expected)
        }
    }
}

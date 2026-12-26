import AidesCore
import Foundation
import Testing

struct ResourceHintLabelTests {
    private let hint = "connector.ga4.resourceHint"

    // The resource editor can appear before the View selects a connector.
    private func check(_ english: [String:Any], _ chinese: [String:Any] = [:]) throws {
        let files: [String:Any] = [
            "component.json": [
                "minAidesVersion":"0.8.3",
                "connectors":[["id":"ga4","entry":"connector/metrics.json"]],
                "views":[["id":"ga4","entry":"views/report.json"]]
            ],
            "connector/metrics.json":["resources":[["id":"property","type":"resource"]]],
            "views/report.json":["presentationVersion":4,"title":"Report","layout":[["type":"text","text":"Report"]]],
            "locales/en.json":english, "locales/zh-Hans.json":chinese
        ]
        _ = try ComponentMessages.preflight(files.mapValues { try JSONSerialization.data(withJSONObject: $0) })
    }

    @Test func optionalHintUsesDeclaredConnectorIDOnly() throws {
        let english = [hint:"Use account/property, e.g. 123/456."]
        try check([:])
        try check(english)
        try check(english, [hint:"填写账号和属性编号，例如 123/456。"])
        for key in ["connector.metrics.resourceHint", "connector.ga4.resourceHints", "view.ga4.resourceHint",
                    "connector.property.resourceHint", "connector.unknown.resourceHint", "connector.ga4.scope"] {
            try check([key:"Custom text with {value}"])
        }
    }

    @Test func hintsCannotTakeArgumentsOrOverrideMissingEnglish() throws {
        for value: Any in ["Select {resource}", ["other":"Select {count}"]] {
            #expect(throws: StorageError.self) { try check([hint:value]) }
            #expect(throws: StorageError.self) { try check([hint:"Select a property"], [hint:value]) }
        }
        #expect(throws: StorageError.self) { try check([:], [hint:"选择属性"]) }
    }
}

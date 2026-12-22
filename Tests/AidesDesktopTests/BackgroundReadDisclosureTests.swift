import AidesCore
import Testing
@testable import AidesDesktop

struct BackgroundReadDisclosureTests {
    @Test func disclosesOnlyMappedParametersInRequestOrder() {
        let execution = ComponentJSON.object([
            "bind":.array([.string("place")]),"fixed":.object(["unit":.string("metric")]),
            "query":.array([.string("place"),.string("unit"),.string("days"),.string("missing")])
        ])
        let fields = BackgroundReadDisclosure.fields(execution,
            configuration:.object(["place":.string("city"),"other":.string("private")]),
            input:.object(["place":.string("wrong"),"unit":.string("wrong"),"days":.number(3)]))
        #expect(fields == ["place = city","unit = metric","days = 3"])
    }
}

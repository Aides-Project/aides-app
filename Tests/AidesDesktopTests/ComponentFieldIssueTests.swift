import AidesCore
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentFieldIssueTests {
    typealias JSON = ComponentJSON

    @Test func untouchedFormsStayQuietAndEditedFieldsExplainWhatToFix() {
        let input = JSON.object(["type":.string("input"), "required":.bool(true)])
        func issue(_ value: JSON?, edited: Bool = true, type: String = "input") -> PageField.Issue? {
            PageField.issue(input.updating("type",.string(type)), value:value, choices:[], documents:[], edited:edited)
        }
        #expect(issue(nil, edited:false) == nil)
        #expect(issue(.string(" "), edited:false) == nil)
        #expect(issue(.array([]), edited:false, type:"multiselect") == nil)
        #expect(issue(.string(" ")) == .required)
        #expect(issue(.string("Done")) == nil)
        #expect(issue(.null, type:"decimal") == .decimal(8))
        #expect(issue(.null, type:"number") == .number)
        #expect(issue(.array([]), type:"multiselect") == .noChoices)
        let range = JSON.object(["start":.string("2028-03-02"), "end":.string("2028-03-01")])
        #expect(issue(range, type:"dateRange") == .dateOrder)
        #expect(issue(range.updating("start",.string("2028-02-30")), type:"dateRange") == .date)
        #expect(issue(range.updating("start",.string("2028-02-29")), type:"dateRange") == nil)
    }

    @Test func staleVersionIsNotReplacedWithAnotherDocument() {
        let file = JSON.object(["type":.string("file"), "required":.bool(true)])
        let saved = JSON.object(["id":.string("one"), "version":.number(3)])
        func issue(_ value: JSON) -> PageField.Issue? {
            PageField.issue(file,value:value,choices:["one"],documents:[saved],edited:false)
        }
        #expect(issue(.object([:])) == nil)
        #expect(issue(saved) == nil)
        #expect(issue(saved.updating("version",.number(1))) == .file)
        #expect(issue(saved.updating("id",.string("other"))) == .file)
    }

    @Test func authorizationLabelsAreScopedToTheReviewedService() {
        let publish = ServiceAccountForm.serviceAction("posts.publish",entry:"wordpress")
        #expect(publish != nil)
        #expect(publish != ServiceAccountForm.serviceAction("posts.read",entry:"wordpress"))
        #expect(ServiceAccountForm.serviceAction("posts.publish",entry:"unfamiliar") == nil)
        #expect(ServiceAccountForm.serviceAction("write",entry:"airtable") != nil)
        #expect(ServiceAccountForm.serviceAction("read",entry:"airtableagent") != nil)
        #expect(ServiceAccountForm.signInPurpose("offline_access") != "offline_access")
        #expect(ServiceAccountForm.signInPurpose("unknown") == "unknown")
    }

    @Test func onlyTheCurrentSourceOffersAnOpaqueContinuation() throws {
        let field = JSON.object(["type":.string("input"), "id":.string("cursor")])
        let next = JSON.object(["type":.string("text"), "source":.string("rows"), "fields":.array([.string("next")])])
        let source = JSON.object(["id":.string("rows"), "operation":.string("records"),
                                  "input":.object(["cursor":.string("$state.cursor"), "sort":.string("$state.sort")])])
        let list = JSON.object(["type":.string("list"), "source":.string("rows"), "fields":.array([.string("title")])])
        let content = JSON.object(["title":.string("Demo"), "layout":.array([field, next, list]), "dataSources":.array([source])])
        let page = try ComponentPage(content)
        let repeated = try ComponentPage(content.updating("actions", .array([source.updating("id",.string("change"))])))
        func pager(_ value: String, current: Bool = true, kind: String = "view",
                   definition: ComponentPage? = nil) -> PresentationContinuation? {
            PresentationContinuation(node:field,page:definition ?? page,
                data:["rows":.object(["status":.string("partial"), "items":.array([]), "next":.string(value)])],
                fields:.object(["cursor":.string("prior")]),
                binding:.object(["kind":.string(kind),"enabled":.bool(true)]),
                refresh:{},currentSources:current ? ["rows"] : [])
        }
        let old = JSON.object(["cursor":.string("prior"),"sort":.string("title")])
        let changed = old.updating("sort",.string("date"))
        #expect(PresentationContinuation.resetCursor(on:page,from:old,to:changed).text("cursor") == "")
        #expect(PresentationContinuation.resetCursor(on:repeated,from:old,to:changed) == changed)
        let unrelated = old.updating("draft",.string("new"))
        #expect(PresentationContinuation.resetCursor(on:page,from:old,to:unrelated) == unrelated)
        #expect(PresentationContinuation.showsCursor(next,page:page))
        #expect(!PresentationContinuation.showsCursor(next,page:repeated))
        #expect(pager("opaque")?.next == "opaque")
        #expect(pager("prior")?.next == nil)
        #expect(pager("bad\n")?.next == nil)
        #expect(pager("opaque",current:false)?.next == nil)
        #expect(pager("opaque",kind:"widget") == nil)
        #expect(pager("opaque",definition:repeated) == nil)
    }
}

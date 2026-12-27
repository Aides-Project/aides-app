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
}

import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct EcoDraftsTests {
    @Test func retainUserEditsOnly() throws {
        let input = ComponentJSON.object(["id":.string("draft"),"type":.string("input")])
        let action = ComponentJSON.object(["id":.string("create"),"operation":.string("create")])
        let page = try ComponentPage(.object(["title":.string("Form"), "layout":.array([input]),
            "state":.object(["new":.bool(true)]), "actions":.array([action])]))
        let binding = ComponentJSON.object(["configuration":.object(["resource":.string("work")])])
        var form = ComponentActionForm()
        for (name, type) in [("draft","input"), ("file","file"), ("ticket","picker"),
                             ("prefill","input"), ("resource","input"), ("other","input")] {
            var node = input.updating("id",.string(name)).updating("type",.string(type))
            if name == "ticket" { node = node.updating("source",.string("offers")) }
            if name == "prefill" { node = node.updating("initialField",.string("title")) }
            form.fields = form.fields.updating(name,.string("typed"))
            form.userEdited(node)
        }
        form.fields = form.fields.updating("other",.string("host")).updating("token",.string("secret"))
        _ = try form.begin(action,row:.object(["handle":.string("ticket")]),data:[:])
        form.result = .object(["digest":.string("digest")])
        form.discardSubmission(on:page,binding:binding)
        #expect(form.fields == .object(["draft":.string("typed"),"new":.bool(true),"resource":.string("work")]))
        #expect(form.submittedRow == nil && form.submittedFields == nil)
        #expect(form.result == nil && form.actionID == nil)
    }
}

#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct AppleGatewayNoticeTests {
    @Test func pageRequestsPinWorkspaceAndProjectAndShowActualExecutor() async throws {
        let workspace = UUID(), area = UUID(), project = UUID(), executor = UUID(), origin = UUID()
        let binding = ComponentJSON.object(["id":.string(UUID().uuidString), "installation":.string("test"),
            "entry":.string("panel"),"kind":.string("view"), "enabled":.bool(true), "version":.number(1),
            "area":.string(area.uuidString),"projects":.array([.string(project.uuidString)])])
        let installation = ComponentJSON.object(["id":.string("test"),"hostRequirements":.object(["apple":.number(1)])])
        let client = ComponentClient(area:area,project:project) { payload in
            if payload["action"] == .string("catalog") {
                return .object(["workspaceID":.string(workspace.uuidString),"revision":.number(1),
                    "installations":.array([installation]),"hostCapabilities":HostCapability.advertisement,
                    "bindings":.array([binding])])
            }
            #expect(payload["workspaceID"] == .string(workspace.uuidString))
            #expect(payload["project"] == .string(project.uuidString))
            return .object(["originDevice":.string(origin.uuidString),"executionDevice":.string(executor.uuidString)])
        }
        await client.refresh()
        for action in ["invoke","approve"] {
            let result = try await client.pageRequest(action,binding:binding)
            #expect(DecisionDevices(result).origin == origin)
            #expect(DecisionDevices(result).executor == executor)
        }
    }

    @Test func calendarApprovalWarnsAboutRepetitionAndSharingOnPageAndChat() throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let localization = DesktopLocalization(preferences:preferences)
        DesktopLocalization.$shared.withValue(localization) {
            let warning = "Changes may sync to other devices and notify people who share the calendar."
            for scope in ["this","future","create"] {
                let notice = (scope == "this" ? "This occurrence only\n" :
                    scope == "future" ? "This occurrence and all following occurrences\n" : "") + warning
                let target = "Target\n" + notice
                let summary = "delete\ndelete, outbound\n" + target + "\n\nSelected source\n{}"
                let review = ComponentJSON.object(["operation":.string("delete"),"arguments":.string("{}"),
                    "effects":.array([.string("delete"),.string("outbound")]),"target":.string(target),
                    "resources":.array([.string("Selected source")]),"appleNotice":.string(notice)])
                localization.language = .english
                let en = OperationReview(summary:summary,detail:review)?.destination ?? ""
                #expect(en.contains("notify people"))
                #expect(en.contains("following occurrences") == (scope == "future"))
                #expect(en.contains("occurrence only") == (scope == "this"))
                localization.language = .simplifiedChinese
                let zh = OperationReview(summary:summary,detail:review)?.destination ?? ""
                #expect(zh.contains("共享此日历"))
                #expect(zh.contains("之后") == (scope == "future"))
                #expect(zh.contains("仅本次") == (scope == "this"))
                #expect(OperationReview(summary:"tampered",detail:review) == nil)
            }
        }
    }

    @Test func submittedWriteCannotBeResentByAnUnchangedTopLevelButton() throws {
        var form = ComponentActionForm()
        let button = ComponentJSON.object(["id":.string("save"),"operation":.string("create")])
        func op(_ action:String, capability:String = "apple") -> ComponentJSON {
            .object(["execution":.object(["adapter":.string("host"),"capability":.string(capability),"action":.string(action)])])
        }
        let receipt = ComponentJSON.object(["status":.string("submitted"),"readBack":.bool(false)])
        _ = try form.begin(button,row:.null,data:[:])
        #expect(AppleWriteReceipt(form,operation:op("create")) == nil)
        form.result = receipt
        for action in ["create","update","delete"] {
            #expect(AppleWriteReceipt(form,operation:op(action))?.blockedAction == "save")
            #expect(AppleWriteReceipt(form,operation:op(action))?.status == .submitted)
        }
        #expect(AppleWriteReceipt(form,operation:op("read")) == nil)
        #expect(AppleWriteReceipt(form,operation:op("execute")) == nil)
        #expect(AppleWriteReceipt(form,operation:op("create",capability:"service")) == nil)
        form.fields = .object(["title":.string("Changed")])
        #expect(AppleWriteReceipt(form,operation:op("create")) == nil)
        _ = try form.begin(button,row:.object(["id":.string("row")]),data:[:])
        form.result = receipt
        let write = try #require(AppleWriteReceipt(form,operation:op("update")))
        #expect(write.blockedAction == nil)
        form.result = .object(["status":.string("verified"),"readBack":.bool(true)])
        let verified = try #require(AppleWriteReceipt(form,operation:op("update")))
        form.fields = .object([:])
        #expect(form.result == nil)
        #expect(verified.status == .verified)
        _ = try form.begin(button,row:.null,data:[:])
        let picked = try #require(AppleWriteReceipt(form,operation:op("create"),confirmed:true))
        #expect(picked.blockedAction == "save")
        #expect(picked.status == .completed)
    }

    @Test func distinctFailuresAndLocalizedPickupUseTheSameDisplayPath() throws {
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let localization = DesktopLocalization(preferences:preferences)
        DesktopLocalization.$shared.withValue(localization) {
            let failures = ["partial","unknown","timeout","cancelled","offline","locked","headless","conflict"]
            let messages = failures.map { code in
                let value = ComponentJSON.object(["appleFailure":.string(code),"status":.string("failed")])
                localization.language = .english
                let en = value.appleGatewayNotice
                #expect(value.pickupNotice == en)
                localization.language = .simplifiedChinese
                #expect(value.pickupNotice != en)
                return en
            }
            #expect(Set(messages).count == failures.count)
            #expect(ComponentJSON.object(["appleFailure":.string("untrusted")]).appleGatewayNotice == nil)
        }
    }
}
#endif

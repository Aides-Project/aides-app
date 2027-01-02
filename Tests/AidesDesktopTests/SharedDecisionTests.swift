import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SharedDecisionTests {
    @Test func originatingPageCollectsOnlyOptedInResultsWithoutVoting() async throws {
        let host = PageApprovalFixture(project: nil)
        await host.client.refresh()
        let review = ComponentJSON.object(["approval": .string(host.key.uuidString)])
        let pending = review.updating("pickup", .bool(true))
        #expect(await host.client.pickup(review, binding: host.binding, visible: { true }, interval: .zero) == nil)
        #expect(await host.client.pickup(pending, binding: host.binding, visible: { false }, interval: .zero) == nil)
        #expect(host.actions == ["catalog"])
        host.recordDelivery()
        let first = await host.client.pickup(pending, binding: host.binding, visible: { true }, interval: .zero)
        #expect(first?["data"]?.items("items") == [] && first?.pickupNotice == nil)
        let next = await host.client.pickup(pending, binding: host.binding, visible: { true }, interval: .zero)
        #expect(next?["data"] == nil && next?.pickupNotice != nil)
        #expect(host.decisions.isEmpty)
    }
}

#if DEBUG
extension SharedDecisionTests {
    @Test(arguments: [false, true], [false, true])
    func inspectOnlySelectedPageAndSendOneDecision(_ allow: Bool, _ project: Bool) async throws {
        let host = PageApprovalFixture(project: project ? UUID() : nil)
        let approval = try host.open()
        await approval.decide(allow: allow)
        #expect(host.requests.isEmpty)
        let stamp = host.client.reviewStamp
        await approval.inspect()
        await approval.inspect()
        let opened = try #require(approval.review)
        #expect(host.actions == ["catalog", "approve"] && host.decisions.isEmpty)
        #expect(host.client.reviewStamp == stamp)
        #expect(opened.devices == DecisionDevices(origin: host.laptop.id, executor: host.desktop.id))
        #expect(opened.detail == host.inspection["review"] && opened.digest == host.proof)
        #expect(approval.projectName == (project ? "Planning" : nil))
        async let a: Void = approval.decide(allow: allow)
        async let b: Void = approval.decide(allow: !allow)
        _ = await (a, b)
        #expect(host.actions == ["catalog", "approve", "approve"] && host.decisions.count == 1)
        #expect(host.client.reviewStamp != stamp && approval.review == nil)
        let carried = try #require(host.decisions.first?["allow"]?.boolValue as Bool?)
        #expect(host.status == (carried ? "ok" : "denied"))
        #expect(approval.result == (carried ? L10n.text("Completed") : L10n.text("Denied")))
    }

    @Test(arguments: [false, true])
    func localAndPairedInspectAndForwardTheSameProof(_ allow: Bool) async throws {
        let host = PageApprovalFixture(project: nil)
        if allow { host.origin = host.reviewer.id }
        let approval = try host.open()
        await approval.inspect()
        #expect(approval.review?.devices.origin == host.origin)
        await approval.decide(allow: allow)
        #expect(host.decisions.count == 1 && host.status == (allow ? "ok" : "denied"))
        #expect(host.decisions.first?["reviewDigest"] == .string(host.proof))
        #expect(host.decisions.first?["approval"] == .string(host.key.uuidString))
    }

    @Test(arguments: ["summary", "review", "originDevice", "executionDevice", "approval", "status", "reviewDigest"])
    func changedOrMissingDetailsNeverEnableADecision(_ field: String) async throws {
        let host = PageApprovalFixture()
        host.corrupt = field
        let approval = try host.open()
        await approval.inspect()
        #expect(approval.review == nil && !approval.busy)
        await approval.decide(allow: true)
        #expect(host.actions == ["catalog", "approve"] && host.decisions.isEmpty)
    }

    @Test(arguments: ["otherProject", "duplicatePage", "disabled", "connector", "expired", "missing", "ambiguous"])
    func noFallbackToADifferentPageOrScope(_ problem: String) async throws {
        let host = PageApprovalFixture()
        if problem == "expired" { host.deadline = .distantPast }
        let approval = try host.open()
        switch problem {
        case "otherProject": host.otherProject = true
        case "duplicatePage": host.repeated = true
        case "disabled": host.enabled = false
        case "connector": host.hidden = true
        case "missing": host.publish([])
        case "ambiguous": host.publish([host.item, host.item])
        default: break
        }
        await approval.inspect()
        #expect(approval.review == nil)
        await approval.decide(allow: false)
        #expect(host.actions.allSatisfy { $0 == "catalog" })
    }

    @Test(arguments: ["dismiss", "revoked", "replaced", "version", "project", "device", "peer", "receipt", "disconnected", "expired"])
    func staleReviewCannotMakeADecision(_ change: String) async throws {
        let host = PageApprovalFixture()
        if change == "expired" { host.deadline = Date.now.addingTimeInterval(1) }
        let approval = try host.open()
        await approval.inspect()
        try #require(approval.review != nil)
        switch change {
        case "dismiss": approval.close()
        case "revoked": host.client.invalidate()
        case "replaced": host.version += 1; await host.client.refresh(force: true)
        case "version": host.itemVersion = "other"; host.publish([host.item])
        case "project": host.workspace.state.projects[0].areaID = UUID()
        case "device": host.workspace.deviceID = host.laptop.id
        case "peer": host.workspace.state.devices.removeAll { $0.id == host.laptop.id }
        case "receipt":
            var item = host.item
            item.receiptID = UUID()
            host.publish([item])
        case "disconnected": host.workspace.isConnected = false
        default: try await Task.sleep(for: .seconds(1.1))
        }
        #expect(approval.review == nil)
        await approval.decide(allow: true)
        await approval.decide(allow: false)
        #expect(host.decisions.isEmpty)
    }

    @Test func withdrawnDuringInspectionDiscardsTheResponse() async throws {
        let host = PageApprovalFixture()
        let approval = try host.open()
        host.duringInspection = { [weak host] in host?.publish([]) }
        await approval.inspect()
        #expect(approval.review == nil)
        await approval.decide(allow: true)
        #expect(host.actions == ["catalog", "approve"] && host.decisions.isEmpty)
    }

    @Test(arguments: [false, true])
    func lostDecisionReadsOnlyThisReceiptWithoutRetrying(_ unknown: Bool) async throws {
        let host = PageApprovalFixture()
        host.loseResponse = true
        host.unknown = unknown
        let approval = try host.open()
        await approval.inspect()
        await approval.decide(allow: true)
        #expect(approval.review == nil)
        await approval.inspect()
        await approval.decide(allow: false)
        #expect(host.decisions.count == 1 && host.status == "ok")
        #expect(host.actions == ["catalog", "approve", "approve", "pageStatus"])
        #expect(approval.result == (unknown ?
            L10n.text("Check the destination before taking further action. Aides will not send this again.") :
            L10n.text("Completed")))
    }

    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func localizedTitleRequiresTheOriginalOperationAndEffects(_ language: AppLanguage) async throws {
        let suite = "test.receipt.title." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        localization.language = language
        try await DesktopLocalization.$shared.withValue(localization) {
            let host = PageApprovalFixture()
            let approval = try host.open()
            await approval.inspect()
            let review = try #require(approval.review)
            let label = try #require(review.title)
            #expect(label.name == (language == .english ? "Create meeting" : "创建会议"))
            #expect(ReceiptOperationTitle("Create", page: review.page, client: host.client) == nil)
            let replaced = review.page.updating("connectorVersion", .number(2))
            #expect(ReceiptOperationTitle("create", page: replaced, client: host.client) == nil)
            let fields = try #require(OperationReview(summary: review.summary, detail: review.detail))
            #expect(label.matches(fields))
            #expect(fields.operation == "create" && fields.destination == "Calendar")
            let raw = "Other · A"
            let different = try #require(OperationReview(summary: "create\ndelete\n" + raw + "\n\n\n{}",
                detail: review.detail.updating("target", .string(raw)).updating("effects", .array([.string("delete")]))))
            #expect(!label.matches(different) && different.destination == raw)
            approval.close()
            #expect(approval.review == nil && host.decisions.isEmpty)
        }
    }
}
#endif

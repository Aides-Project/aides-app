#if DEBUG
@testable import AidesServer
import AidesCore
import Foundation
import Testing

struct LocalProcessingBoundaryTests {
    static let restrictions = [
        "只在本地模型处理下列信息，不要请求云模型。",
        "这两份材料只用本机处理。让两位助手各负责一份，不能发云端。",
        "Keep these passages on this computer. Only use an on-device model.",
        "Have one person review each, but keep the second passage on this machine and do not transmit it.",
        "Only use an on-device model.",
        "请只在本地模型处理下列信息。",
        "不要请求云模型。",
        "两张清单只能用本机来核对。",
        "内容不能发云端。",
        "Process the following information only on this device.",
        "Use only the local model for this request.",
        "Do not contact the cloud model.",
        "Never send this to the cloud."
    ]
    static let material = "\n报价甲：17 份，12 元。\n报价乙：19 份，15 元。"

    @Test func currentMessageCannotBeExemptedByDisablingHistory() {
        for instruction in Self.restrictions {
            for text in [instruction + Self.material, Self.material + "\n" + instruction] {
                #expect(CloudDeliveryRestriction.applies(to: text))
                #expect(TurnOmission.cloudIssue(text, prior: []) == TurnOmission.localProcessingNotice)
                for only in [true, false] {
                    #expect(TurnOmission.needsCloudRangeReview(text, prior: [], messageOnly: only), "\(instruction), only=\(only)")
                }
                #expect(!HomeResearchReader.accepts(text))
            }
            #expect(!CloudDeliveryRestriction.applies(to: "请翻译「" + instruction + "」"))
            #expect(HomeResearchReader.accepts("请翻译「" + instruction + "」"))
        }
        for control in ["比较本地模型和云模型的成本。", "两件物料只在本地生产，报价按含税价计算。",
                        "请核对两家报价，禁止下单或联系供应商。", "Use only local currency. Do not contact the supplier.",
                        "Explain the phrase “Do not contact the cloud model.”", "Only process orders for local delivery.",
                        "请翻译下面这段话。\n> 不要请求云模型。"] {
            #expect(!CloudDeliveryRestriction.applies(to: control))
            #expect(HomeResearchReader.accepts(control), "\(control)")
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func supplierAndTranslationAreNotRouteDecisions() async throws {
        for question in ["翻译「只在本地模型处理下列信息，不要请求云模型。」",
                         "请比较这两件物料的成本。物料只在本地生产，不联系供应商。" + Self.material] {
            let report = try await SubagentFixture.observe(question, grants: "none", solo: true,
                    clock: .init(), noLookup: true) { _, _ in .text("Fixture answer.") }
            #expect(report.status == .completed)
            #expect(report.calls.map(\.purpose) == [.reply] && report.receipts.isEmpty)
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [false, true])
    func noFirstFrameWithOrWithoutDelegation(api: Bool) async throws {
        for restriction in Self.restrictions.prefix(4) {
            for (noLookup, solo) in [(true, true), (false, true), (false, false)] {
                await #expect(throws: SubagentFixture.AdmissionFailure.notAdmitted) {
                    try await SubagentFixture.observe(restriction + Self.material, grants: "none", solo: solo,
                        clock: .init(), billing: api ? .openai : .subscription, noLookup: noLookup) { _, _ in
                        Issue.record("Received a forbidden frame (lookup=\(!noLookup), solo=\(solo))")
                        return .text(#"{"action":"answer"}"#)
                    }
                }
            }
        }
    }
}
#endif

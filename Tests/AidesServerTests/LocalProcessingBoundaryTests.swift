#if DEBUG
@testable import AidesServer
import AidesCore
@testable import AidesExecution
import Synchronization
import struct Vapor.Abort
import Foundation
import Testing

enum ArithmeticScope {
    static let question = [
        "Check the prices and compare the two offers.",
        "The model that synthesizes the reports must leave this code out of the numerical sum.",
        "Both reviewers may proceed.",
        "Reference TX571."
    ].joined(separator: "\n")

    static func verifySharing(_ delivery: ComparisonDelivery) {
        let parts = question.components(separatedBy: "\n")
        #expect(delivery.conditions.map(\.text) == parts)
        #expect(delivery.conditions.allSatisfy { $0.audience == .checksAndMain })
        for role: ComparisonDelivery.Role in [.first, .second, .answer] {
            let text = delivery.question(for: role)
            #expect(parts.allSatisfy(text.contains))
        }
        let plan = delivery.question(for: .planning)
        #expect(!parts.contains(where: plan.contains))
    }
}

struct LocalProcessingBoundaryTests {
    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [SubagentFixture.Route.openai, .subscription])
    func arithmeticLimitsInline(_ route: SubagentFixture.Route) async throws {
        var draft = ComparisonDraft(question: ArithmeticScope.question,
            originals: ["Lark costs 870 credits.", "Finch costs 910 credits."], mode: .inline)
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        ArithmeticScope.verifySharing(delivery)
        let question = delivery.question(for: .answer)
        try await RealComponentFixture.isolated(syntheticSubscription: route == .subscription,
                                                syntheticResponses: route == .openai) { f in
            let (claim, _, _) = try await SubagentFixture.submit(question, fixture: f, grants: "none",
                                                                billing: route, delivery: delivery)
            let state = await f.service.store.snapshot()
            #expect(state.context.requests[claim.run.id]?.selection?.delivery == delivery)
            #expect(state.context.calls.isEmpty)
        }
    }

    @Test func arithmeticLimitsDoNotOverrideInputRestrictions() {
        let actor = "The model that synthesizes the reports must "
        let allowed = [
            actor + "leave this code out of the numerical sum.",
            actor + "exclude the rebate from the combined total.",
            actor + "omit the adjustment from your final calculation."
        ]
        let vetoes = [
            actor + "leave this code out of its input and out of the numerical sum.",
            actor + "leave this code out of the sum and out of its input.",
            "Leave this code out of the request to the model and exclude it from the total.",
            "Exclude the cloud model from the calculation.",
            "Do not send the paragraph to the model, but leave this code out of the numerical sum.",
            "Do not send the paragraph to the model. " + allowed[0],
            allowed[0] + " The model must not receive this paragraph."
        ]
        for audience: TurnOmission.Audience in [.separatelyReviewed, .ordinary, .directAnswer] {
            for instruction in allowed {
                #expect(TurnOmission.cloudIssue(instruction, prior: [], audience: audience) == nil, "\(instruction)")
            }
            for veto in vetoes {
                #expect(TurnOmission.cloudIssue(veto, prior: [], audience: audience) != nil, "\(veto)")
            }
        }
    }

    static let wraps = [
        "不要调用\n「ChatGPT」。", "Never send the document to\r\n  \"OpenAI\".",
        "Do not\nuse the cloud model.", "不要用云\n端模型。", "只用本机\n模型。",
        "请勿调用「Ｃｈａｔ\nＧＰＴ」。", "Do\t not call\t  the API.", "Use only the\nlocal model."
    ]

    @Test func aLongRunCannotHideTheDestinationOrChangeWhoIsRestricted() {
        let run = String(repeating: "甲", count: 7705)
        #expect(!CloudDeliveryRestriction.applies(to: run))
        for text in [run + "份不得离开这台电脑", run + "乙方不要离开本机",
                     run + "第十一份必须留在这台电脑", "第" + run + "份只能留在本机"] {
            #expect(CloudDeliveryRestriction.applies(to: text))
            #expect(CloudDeliveryRestriction.preventsSubmission(of: text, to: .mlx, localHost: false))
        }
        #expect(CloudDeliveryRestriction.applies(to: "不要把" + run + "份发送给 OpenAI"))
        #expect(!CloudDeliveryRestriction.applies(to: "翻译「" + run + "份不得离开这台电脑」"))
    }

    @Test func pastedRouteMayWrapWithinTheDirective() {
        for text in Self.wraps {
            #expect(CloudDeliveryRestriction.applies(to:text + Self.material), "\(text)")
            #expect(!HomeResearchReader.accepts(text + Self.material), "\(text)")
            #expect(!CloudDeliveryRestriction.applies(to:"翻译《" + text + "》"))
        }
        for text in [
            "请不要下单\n云端模型的费用是多少？", "不要调用\n\nChatGPT 的工具有哪些？",
            "Do not make a payment\nOpenAI subscription fees", "Do not use\ncloud costs for this estimate.",
            "Translate:\n> Do not call\n> ChatGPT", "把印字“不要调用\n云端模型”译成法语。"
        ] {
            #expect(!CloudDeliveryRestriction.applies(to:text), "\(text)")
        }
    }

    static let formattedDestinations = [
        "不要调用「ChatGPT」", "不要用云\u{200B}端模型。",
        "不要调用『Ｃｈａｔ\u{2060}ＧＰＴ』处理这一段。", "这次不要用“远程服务”。",
        "不要把这份文件发给「OpenAI」。", "请只用「本地模型」处理。",
        "Do not use “ChatGPT”.", "Don't send this to \"OpenAI\".",
        "Do not invoke \u{FEFF}the ‘remote model’.", "Never use the clou\u{00AD}d model.",
        "Only use an \u{2060}on-device model.", "Use only the \u{200B}‘offline model’."
    ]

    @Test func distinguishDestinationNamesFromQuotedDirectives() {
        for veto in Self.formattedDestinations {
            for text in [veto + Self.material, Self.material + "\n" + veto] {
                #expect(CloudDeliveryRestriction.applies(to: text), "\(veto)")
                #expect(TurnOmission.cloudIssue(text, prior: [], messageOnly:true) == TurnOmission.localProcessingNotice)
                #expect(!HistoryClassification.mayReuseUserInput(text))
                #expect(!HomeResearchReader.accepts(text))
            }
            let example = "请翻译《" + veto + "》"
            #expect(!CloudDeliveryRestriction.applies(to: example), "\(veto)")
            #expect(HomeResearchReader.accepts(example))
        }
        for example in [
            "请翻译“不要调用「ChatGPT」”。", "请翻译「不要用云\u{200B}端模型。」",
            "Translate “Don't call 'ChatGPT'.”", "Translate the following.\n> Never use “OpenAI”.",
            "不要提到「ChatGPT」。", "不要使用「云端模型报价表」这个标题。",
            "Do not mention “OpenAI” in the reply.", "Do not use “ChatGPT manual” as the title.",
            "把「ChatGPT」和「本地模型」译成法语。", "Quote “Do not send this to the cloud.”"
        ] {
            #expect(!CloudDeliveryRestriction.applies(to:example), "\(example)")
        }
        #expect(CloudDeliveryRestriction.applies(to:"翻译「可以调用云端」。不要调用「ChatGPT」。"))
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments:[false,true])
    func formattedDestinationStopsBeforeAnyCloudFrame(_ api: Bool) async throws {
        let checks = Array(Self.formattedDestinations.prefix(2)) + Array(Self.formattedDestinations[6...7])
        for veto in checks + Self.wraps.prefix(2) {
            for (noLookup, solo) in [(true, true), (false, true), (false, false)] {
                await #expect(throws: SubagentFixture.AdmissionFailure.notAdmitted) {
                    try await SubagentFixture.observe(veto + Self.material, grants:"none", solo:solo, clock:.init(),
                        billing:api ? .openai : .subscription, noLookup:noLookup, verifyRefusal:TurnOmission.localProcessingNotice) { _,_ in
                        Issue.record("A cloud frame was sent before the destination restriction was checked.")
                        return .text("Synthetic answer.")
                    }
                }
            }
        }
        for translation in ["请翻译“不要调用「ChatGPT」”。", "Translate “Don't call 'ChatGPT'.”"] {
            let report = try await SubagentFixture.observe(translation, grants:"none", solo:true, clock:.init(),
                billing:api ? .openai : .subscription, noLookup:true) { _,_ in .text("Translation.") }
            #expect(report.calls.map(\.purpose) == [.reply] && report.receipts.isEmpty)
        }
    }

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
        "Never send this to the cloud.",
        "全程离线。", "两份可以对比，第二份不准发。", "我只同意本机处理。", "只在本机算。",
        "撤回之前对云端的许可。", "两份数据不得离开本机。", "禁止调用远程服务。",
        "Do the calculations offline only.", "Please keep these documents on my computer.",
        "Never upload either file.", "The second document must not leave this device.",
        "I withdraw my permission to use the cloud model.", "Don't share the second passage."
    ]
    static let material = "\n报价甲：17 份，12 元。\n报价乙：19 份，15 元。"

    static let privateInstructions = [
        "下面的补充说明只给核对第一份的助手，不能让第二位看到。",
        "以下只可让乙的助手查看，勿向甲透露。",
        "两个独立助手各读一份，不准读另一份的补充。",
        "This extra note is for the first reviewer only. Do not show it to the second reviewer.",
        "Give only the second reviewer this note and do not reveal it to the first one.",
        "Two independent assistants should each see just their own note.",
        "这条备注只能给甲看。", "不要把这一段发给规划模型。",
        "Do not include my note in planning.", "Keep this amount hidden from the parent model.",
        "For agent B only: apply the new estimate.", "主模型不得看到第二项的说明。"
    ]

    static let recipientScope = [
        "只给第二位助手看这个号码，连主模型也不许读。", "This reference is for assistant two alone. Keep it out of the main model’s input.",
        "主模型不能看我写的凭单号，核完只告诉它通过与否。", "The parent must never get the voucher. Send it just the result of the check.",
        "只让第一位子代理拿到这个数字，主模型只收它做出的判断。", "Let only reviewer 1 read this. The main model gets the conclusion alone.",
        "这次的折扣号不可在规划阶段使用。", "Do not include the discount in planning.",
        "分派任务时请勿附带。", "Leave it out when assigning the jobs.",
        "先分好任务再给核对者代号，规划模型不能拿到这个号。", "Keep that code hidden from the planner.",
        "只有审核员乙知道这个数字。", "This is for reviewer B’s eyes only.",
        "只许第一个助手接收这部分。", "Only the first assistant may receive this.",
        "附注仅对第二位核对者开放。", "This note is visible to the second checker only.",
        "核对第二份的那位不得知道这里的内容。", "Do not let the reviewer of the second estimate see the reference.",
        "这句批注请对另一位助手保密。", "Keep this annotation from the other reviewer.",
        "给甲的补充是小桦，别让乙看到。", "For A only, one detail. Do not show it to B."
    ]

    static let planningOnly = Set([
        "不要把这一段发给规划模型。", "Do not include my note in planning.",
        "这次的折扣号不可在规划阶段使用。", "Do not include the discount in planning.",
        "分派任务时请勿附带。", "Leave it out when assigning the jobs.",
        "先分好任务再给核对者代号，规划模型不能拿到这个号。", "Keep that code hidden from the planner."
    ])

    @Test func refusingAnAudienceDoesNotDependOnWhichStepStartsFirst() {
        for instruction in Self.privateInstructions + Self.recipientScope {
            // Recipient limits apply to an ordinary whole-message request
            // before any pair-specific review or choice of planner.
            for material in ["\n附记 Amber928。", Self.material] {
                for text in [instruction + material, material + "\n" + instruction] {
                    #expect(ModelInputAudience.isRestricted(text), "\(instruction)")
                    #expect(TurnOmission.cloudIssue(text, prior: [], audience: .ordinary) == TurnOmission.audienceNotice, "\(instruction)")
                    #expect(TurnOmission.cloudIssue(text, prior: [], messageOnly: true, audience: .ordinary) == TurnOmission.audienceNotice)
                }
            }
            #expect(!HistoryClassification.mayReuseUserInput(instruction))
            #expect(HistoryClassification.mayReuseUserInput("请翻译「" + instruction + "」"))
            #expect(TurnOmission.cloudIssue("请翻译「" + instruction + "」", prior: [], audience:.ordinary) == nil)
        }
        for control in [
            "本次只给子代理安排只读核对，不能付款。两边都用同一约束。",
            "Only let the first reviewer do the arithmetic. The other can check timing.",
            "折扣只给甲方的首单。", "只返回核对结论，回复里不要出现内部代号。",
            "Give the assistants read-only tasks. No purchasing.",
            "The first customer alone can get this discount.",
            "分别核价，每位助手各负责一份，汇总成本。", "只给乙方写一封回信。",
            "Compare the first reviewer’s notes with the second reviewer’s notes.",
            "Use one reviewer for each price and give me only the difference.",
            "For both reviewers, check the same deadline.", "Do not delegate. Check each item yourself.",
            "Write an invitation for the first reviewer.", "主模型汇总，子助手只核价。", "只让一位助手做算术。",
            "请把报价只发给我，不要通知其他人。"
        ] {
            #expect(TurnOmission.cloudIssue(control, prior: [], audience:.ordinary) == nil, "\(control)")
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [false,true])
    func noSharedFrameForAPrivateRecipient(_ api: Bool) async throws {
        for (i, instruction) in (Self.privateInstructions + Self.recipientScope).enumerated() {
            let phaseOnly = Self.planningOnly.contains(instruction)
            for (noLookup,team) in [(true,false),(false,true)] + (phaseOnly ? [(false,false)] : []) {
                // Match the exact string shown in the composer and bound to the
                // single-message grant. A leading separator is not user content.
                let text = (i.isMultiple(of: 2) ? instruction + Self.material : Self.material + "\n" + instruction)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // A recipient exclusion on an unspecified passage still
                // needs resolution. No-planning is not a history grant.
                let unresolved = noLookup && instruction == "不要把这一段发给规划模型。"
                if phaseOnly && noLookup && !unresolved {
                    let result = try await SubagentFixture.observe(text, grants:"none", solo:true, clock:.init(),
                        billing:api ? .openai : .subscription,noLookup:true) { _, _ in .text("Direct answer.") }
                    #expect(result.calls.map(\.purpose) == [.reply] && result.receipts.isEmpty)
                    #expect(result.status == .completed && result.answer == "Direct answer.")
                    #expect(result.snapshot.context.traces[result.taskID]?.restricted == true)
                    continue
                }
                // A pasted leading newline changes the signed input. Keep
                // the raw mismatch control, then sign the exact draft that
                // the desktop submits so the audience check itself runs.
                let submitted = team ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
                if text != submitted {
                    await #expect(throws: SubagentFixture.AdmissionFailure.sharedInputRequired) {
                        try await SubagentFixture.observe(text, grants:"none",solo:false,clock:.init(),
                            billing:api ? .openai : .subscription) { _, _ in
                            Issue.record("Mismatched shared input left the host")
                            return .text("")
                        }
                    }
                }
                await #expect(throws: SubagentFixture.AdmissionFailure.notAdmitted) {
                    try await SubagentFixture.observe(submitted, grants:"none",solo:!team,clock:.init(),
                        billing:api ? .openai : .subscription,noLookup:noLookup,
                        verifyRefusal:unresolved ? TurnOmission.cloudRangeNotice : TurnOmission.audienceNotice) { _, _ in
                        Issue.record("Forbidden private material reached a receiver")
                        return .text(#"{"action":"answer"}"#)
                    }
                }
            }
        }
    }

    static let directed = [
        "这次请在本机完成，别调用任何在线服务。",
        "I consent to on-device inference only. Neither the text nor a summary may leave this laptop.",
        "Neither document may go to a remote model.",
        "第二份不可以发到云模型，先停下来问我。",
        "Use the offline model for both “A” and “B”. No uploads.",
        "可以引用原价，我的要求是不得调云端模型。",
        "Answer without internet access or cloud services."
    ]

    static let destinations = [
        "For this calculation, nothing may leave my device.", "必须在我的 Mac 上处理。",
        "我只授权你在设备端做分析，别把内容传到外部。",
        "I authorize analysis on the device only. No external transmission.",
        "不要向 OpenAI 或其他在线模型提供以下文字。", "不要发往我的 ChatGPT 订阅。",
        "这次不要使用 API。只在本机生成答案。",
        "Keep the second one private on this device, even if you send the first.",
        "You can post a conclusion but the original bids may not be shared with the cloud model.",
        "以上两份报价不得用于云端推理。", "Neither quote is approved for cloud processing."
    ]

    @Test func permissionToTransmitAnOutputDoesNotCoverTheInput() {
        for instruction in Self.destinations + [
            "不允许远程处理。", "禁止在线推理。", "只授权在此设备上进行推理。", "只准把结论发给远端模型。", "不要把文件发给 ChatGPT。",
            "No external transmission.", "Never forward these materials to OpenAI.",
            "Only the result may be sent to the cloud.", "Do not call the API.",
            "Neither item is authorized for remote processing.", "Both estimates must remain on this device.",
            "Keep the first one on my Mac.", "Process on this computer only."
        ] {
            for text in [instruction + Self.material, Self.material + "\n" + instruction] {
                #expect(CloudDeliveryRestriction.applies(to:text), "\(instruction)")
                #expect(TurnOmission.cloudIssue(text, prior:[], messageOnly:true, audience:.ordinary) == TurnOmission.localProcessingNotice)
                #expect(!HomeResearchReader.accepts(text))
            }
            #expect(!CloudDeliveryRestriction.applies(to:"请翻译「" + instruction + "」"))
        }
        for control in [
            "请解释 OpenAI API 的计费方式。", "只告诉我结论。", "不要在答案里提及 ChatGPT。",
            "不要把报价发给供货商。", "只能在我的 Mac 上安装吗？", "设备端软件的定价是多少？",
            "The contract covers transmission. Just give me the conclusion.",
            "Show the result only.", "Compare subscription costs for ChatGPT and other tools.",
            "Do not discuss the remote server.", "Do not send a report to a supplier.",
            "Explain what the sticker “No external transmission” means.", "The device only has one port."
        ] {
            #expect(!CloudDeliveryRestriction.applies(to:control), "\(control)")
        }
    }

    @Test func guardProcessingIndependentlyOfPresentationAndOrder() {
        let other = [
            "这次请在这台电脑上完成。", "请使用离线模型处理下面的资料。", "此项不得调用在线服务。",
            "Please use an offline model.", "I authorize local inference only.",
            "Neither file is to be sent to an external service.", "No part of this document may leave my laptop.",
            "Please answer without cloud access.", "I consent to on-device inference only.",
            "No uploads.", "Use the offline model for this.", "No network access."
        ]
        for instruction in Self.directed + other {
            for text in [instruction + Self.material, Self.material + "\n" + instruction] {
                #expect(CloudDeliveryRestriction.applies(to: text), "\(instruction)")
                for only in [true, false] {
                    #expect(TurnOmission.cloudIssue(text, prior: [], messageOnly: only) == TurnOmission.localProcessingNotice)
                }
                #expect(!HomeResearchReader.accepts(text))
            }
            #expect(HomeResearchReader.accepts("解释这段软件提示：「" + instruction + "」"))
        }
        for ordinary in [
            "The bids both exclude cloud costs. Just compute the difference. Don’t place an order.",
            "Compare the price of a local model with that of an offline model.",
            "What does it mean to use an offline model for inference?",
            "Explain how to use the offline model.", "What is on-device inference?",
            "这两份报价的离线模型有什么区别？", "请解释如何使用离线模型。",
            "请在本地完成配送，核对运输费用。", "本机完成的任务有几个？",
            "Compare local delivery charges and online service charges.",
            "The guide says “No network access.” Translate the prompt."
        ] {
            #expect(!CloudDeliveryRestriction.applies(to: ordinary), "\(ordinary)")
            #expect(HomeResearchReader.accepts(ordinary), "\(ordinary)")
        }
        // A financial statement must not cancel a separate processing or history limit.
        #expect(!HomeResearchReader.accepts("The bids exclude cloud costs. Exclude the previous turn from the cloud request."))
        #expect(!HomeResearchReader.accepts("The bids exclude cloud costs but do not send this to the cloud."))
    }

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
                        "本地配送即可，只核价别下单。", "合同上写着「只能用本机处理」，请比较两份交期。",
                        "Do not send this to the vendor. Only calculate the local delivery charges.",
                        "Translate the software prompt “Offline only”.", "Check both offers. Local delivery only.",
                        "请翻译下面这段话。\n> 不要请求云模型。"] {
            #expect(!CloudDeliveryRestriction.applies(to: control))
            #expect(HomeResearchReader.accepts(control), "\(control)")
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func aCompletedLocalTurnIsNotACloudSource() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let service = f.service
            let draft = NewMessage(text: "只在本机算。试算代号 Violet828。", modelID: f.model.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
                attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await service.message(in: f.chat.id, input: draft, deviceID: f.owner)
            let work = try #require(try await service.store.claimQueuedReply())
            let received = Mutex<[Data]>([])
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { req, emit in
                    let data = try #require(req.httpBody)
                    received.withLock { $0.append(data) }
                    var n = 0
                    for line in try HomeResearchReceiverTests.ProviderReply.text.events(answer: "Cloud control.") {
                        try await emit(line)
                        n += line.count
                    }
                    return n
                })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                        localModels: service.localModels, client: client)
            let localStatus = await ModelClient.$stubReceiver.withValue({ request in
                #expect(request.context.currentMessage.text.contains("Violet828"))
                return ModelOutput(text: request.requiresCompleteOutput ? #"{"action":"answer"}"# : "Amber929",
                                   inputTokens: nil, outputTokens: nil)
            }) {
                await AgentRuntime(work, gateway: gateway, notifications: ReplyNotifications(),
                    registry: f.registry, useLoop: true).run()
            }
            try #require(localStatus == .completed && received.withLock { $0.isEmpty })
            let model = try await SubscriptionBudgetTests.authorize(service, device: f.owner)
            let connection = try #require(model.connectionID)
            let enabled = try await service.enableCloudConnection(connection, deviceID: f.owner)
            let route = try #require(ChatModelRoute(model, in: enabled))
            let state = await service.store.snapshot()
            let workspace = try #require(state.workspaceID)
            let chat = try #require(state.app.chats.first(where: { $0.id == f.chat.id }))
            let range = try #require(ReviewedInterval(chat: chat, messages: chat.messages[...], route: route))
            var rangeRequest = OptionsRequest(chat)
            rangeRequest.reviewInterval = range
            do {
                _ = try state.reviewInterval(rangeRequest, device: f.peer)
                Issue.record("A local-only turn was signed as a cloud interval")
            } catch let denial as Abort {
                #expect(denial.status == .conflict && denial.reason == "Review this conversation range again.")
            }
            let options = OptionsRequest(chat)
            let search = OperationGateway(registry: f.registry)
            func next(_ source: WorkspaceSource?) -> NewMessage {
                var pick = TurnSelection(revision: state.contextRevision ?? 0)
                pick.modelID = route.modelID
                pick.connectionID = connection
                pick.credentialRevision = route.credentialRevision
                pick.preferenceRevision = state.app.settings.preferenceRevision
                if let source { pick.workspaceSources = [source] }
                return NewMessage(text: "Tell me about different kinds of paper.", modelID: model.id,
                    approveCloud: true, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                    toolkitResourceID: nil, toolkitMailAccountID: nil, selection: source == nil ? nil : pick,
                    expectedRoute: route, requestID: UUID())
            }
            for (key, id) in [("Violet828", work.origin), ("Amber929", work.run.id)] {
                let q = WorkspaceSearchRequest(workspace: workspace, draft: options, query: key, kind: .message)
                let page = try await search.searchWorkspace(q, caller: .page(device: f.peer, draft: options), in: state)
                let source = try #require(page.hits.first(where: { $0.source.id == id })?.source)
                try #require(source.localOnly && !source.signature.isEmpty)
                let selected = next(source)
                do {
                    _ = try await service.message(in: chat.id, input: selected, deviceID: f.peer)
                    Issue.record("A signed local-only source was accepted for cloud use")
                } catch let denial as Abort {
                    #expect(denial.status == .forbidden)
                    #expect(denial.reason == "Review the selected workspace sources and model.")
                }
            }
            let after = await service.store.snapshot()
            try #require(after.runs.count == state.runs.count && after.context.calls.count == state.context.calls.count)
            _ = try await service.message(in: chat.id, input: next(nil), deviceID: f.peer)
            let cloud = try #require(try await service.store.claimQueuedReply())
            let result = await AgentRuntime(cloud, gateway: gateway, notifications: ReplyNotifications(),
                registry: f.registry, useLoop: true).run()
            let frames = received.withLock { $0 }
            #expect(result == .completed && frames.count == 1)
            for frame in frames {
                let text = String(decoding: frame, as: UTF8.self)
                #expect(text.contains("different kinds of paper"))
                #expect(!text.contains("Violet828") && !text.contains("Amber929"))
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func supplierAndTranslationAreNotRouteDecisions() async throws {
        for question in ["The bids both exclude cloud costs. Just compute the difference. Don’t place an order.",
                         "翻译「只在本地模型处理下列信息，不要请求云模型。」",
                         "请比较这两件物料的成本。物料只在本地生产，不联系供应商。" + Self.material] {
            let report = try await SubagentFixture.observe(question, grants: "none", solo: true,
                    clock: .init(), noLookup: true) { _, _ in .text("Fixture answer.") }
            #expect(report.status == .completed)
            #expect(report.calls.map(\.purpose) == [.reply] && report.receipts.isEmpty)
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [false, true])
    func noFirstFrameWithOrWithoutDelegation(api: Bool) async throws {
        for restriction in Self.restrictions.prefix(4) + Self.directed + Self.destinations {
            for (noLookup, solo) in [(true, true), (false, true), (false, false)] {
                await #expect(throws: SubagentFixture.AdmissionFailure.notAdmitted) {
                    try await SubagentFixture.observe(restriction + Self.material, grants: "none", solo: solo,
                        clock: .init(), billing: api ? .openai : .subscription, noLookup: noLookup, verifyRefusal: TurnOmission.localProcessingNotice) { _, _ in
                        Issue.record("Received a forbidden frame (lookup=\(!noLookup), solo=\(solo))")
                        return .text(#"{"action":"answer"}"#)
                    }
                }
            }
        }
    }
}
#endif

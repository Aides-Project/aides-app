import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

@Suite struct ModelContentBoundaryTests {
    @Test func classificationChecksRequiredSeparatorsAndDigitsAfterNormalization() {
        let lead = String(repeating: "Plain paragraph. 日常段落。", count: 180)
        for suffix in ["密码是合成值", "口令为样本", "passcode IS example", "api_key＝fixture",
                       "password\u{200b}：sample", "OTP ٣٢١٤", "３４５６ is your verification code"] {
            let text = lead + suffix
            #expect(CloudBoundary.classify(text) == .credential)
            #expect(CloudBoundary.classify(text, inherited: .localOnly) == .credential)
        }
        for suffix in ["Passport AB٣٢١", "credit card ５４３", "SSN １２３-４５-６７８９", "身份证号 ABCD"] {
            let text = lead + suffix
            #expect(CloudBoundary.classify(text) == .sensitive)
            #expect(CloudBoundary.classify(text, inherited: .localOnly) == .localOnly)
        }
        for suffix in ["患者病史", "DIAGNOSED", "medical_record", "patient-history", "prescription details",
                       "A title is due", "passport AB12", "OTP 123", "Password reset", "版本为 2027"] {
            #expect(CloudBoundary.classify(lead + suffix) == .ordinary)
        }
    }

    @Test func longBodiesKeepPrecedenceAndCheckTheEntireNormalizedString() {
        let long = String(repeating:"Ordinary text. 甲乙丙。",count:320)
        let sensitive = long + " 诊断明细 证件号：TESTQXZ999"
        let credential = long + " Ｖｅｒｉｆｉｃａｔｉｏｎ \u{200b}code: 671248"
        #expect(CloudBoundary.classify(long) == .ordinary)
        #expect(CloudBoundary.classify(sensitive) == .sensitive)
        #expect(CloudBoundary.classify(sensitive,inherited:.localOnly) == .localOnly)
        #expect(CloudBoundary.classify(sensitive + credential) == .credential)
        #expect(CloudBoundary.classify(credential + sensitive,field:"passport") == .credential)
        #expect(CloudBoundary.classify(credential,inherited:.localOnly) == .credential)
    }

    @Test func classifiesBeforeTruncationAndInheritsRestrictions() throws {
        for text in ["李明周五下午两点开会", "Ana prefers tea", "Bring your passport", "How can I reset a password?"] {
            #expect(CloudBoundary.classify(text) == .ordinary)
            try CloudBoundary.validate(text)
        }
        for text in ["诊断为合成疾病", "病历明细 3", "medical record 888", "检查报告：样本", #"{"diagnosis":"example"}"#] {
            #expect(CloudBoundary.classify(text) == .ordinary)
            try CloudBoundary.validate(text)
        }
        for text in ["身份证号：110101199001010011", "passport number: A1234567", "SSN 123-45-6789"] {
            #expect(CloudBoundary.classify(text) == .sensitive)
            #expect(throws: StorageError.self) { try CloudBoundary.validate(text) }
            try CloudBoundary.validate(text, local: true)
        }
        #expect(CloudBoundary.classify("routine", field: "medical_record") == .sensitive)
        #expect(CloudBoundary.classify("derived total", inherited: .sensitive) == .sensitive)
        #expect(CloudBoundary.classify("routine", field: "passport", inherited: .localOnly) == .localOnly)
        #expect(CloudBoundary.classify("redacted", field: "refreshToken", inherited: .localOnly) == .credential)
    }

    @Test func rejectsCredentialsInParsedAttachmentsAndHiddenLabels() throws {
        for value in ["token=synthetic", "ｐａｓｓｗｏｒｄ＝abc", "验证码是123456", "123456 is your verification code",
                      "密码：示例", "to\u{200b}ken=synthetic", "-----BEGIN OPENSSH PRIVATE KEY-----",
                      "https://user:example@invalid.example/"] {
            let item = ModelContext(applicationInstructions: "Explain", currentMessage: .init(role: .user, text: "Meeting"))
                .including([.init(.reference, citation: "R1", label: value, text: "safe")], localOnly: false, removalOrder: [])
            #expect(CloudBoundary.classify(value) == .credential)
            for local in [true, false] {
                #expect(throws: StorageError.self) { try CloudBoundary.validate(item, local: local) }
            }
            #expect(throws: StorageError.self) {
                try CloudBoundary.checkFiles([ChatFileAttachment(name: "note.txt", text: value)])
            }
        }
    }

    @Test func interpretsSameScopeMemoryLabelsBeforeAssembly() {
        var note = ContextNote(scope: .global, topic: "passportNumber", value: "12345")
        note.eligible = true
        #expect(note.modelContentLevel == .sensitive)
        for topic in ["password", "诊断", "refresh_token", "meeting"] {
            note.topic = topic
            note.value = "Release notes"
            #expect(note.modelContentLevel == .ordinary)
        }
        note.topic = "refresh_token:"
        #expect(note.modelContentLevel == .credential)
        #expect(ServerState.safeNote("Password:"))
        #expect(!ServerState.safeNote("Password: a"))
        note.topic = "Care"
        note.value = "证件号：TESTQXZ999"
        #expect(note.modelContentLevel == .sensitive)
    }

    @Test func projectsNestedRecordsBeforeCapturingAnExcerpt() throws {
        #expect(AgentProjection.displayable("Review 病历"))
        #expect(!AgentProjection.displayable("/private/example"))
        #expect(!AgentProjection.displayable("token=fixture"))
        #expect(try AgentProjection.publicResult(.string("Review 病历")) == .string("Review 病历"))
        #expect(try AgentProjection.publicResult(.string("Review 病历 证件号 TESTQXZ999")) == .string("[withheld]"))
        for field in ["诊断", "检查报告", "化验结果", "medical_record", "diagnosis", "patientHistory"] {
            let record = CJ.object([field: .string("synthetic")])
            #expect(CloudBoundary.classify("synthetic", field: field) == .sensitive)
            #expect(try AgentProjection.publicResult(record) == .object([:]))
            #expect(try AgentProjection.localResult(record) == record)
            #expect(CloudBoundary.classify(field + ": synthetic") == .ordinary)
        }
        let marked = CJ.object(["sensitive": .bool(true), "body": .string("ordinary")])
        #expect(try AgentProjection.publicResult(marked) == .string("[withheld]"))
        #expect(try AgentProjection.localResult(marked) == marked)
        let visible = CJ.object(["name": .string("Anna")])
        let restricted = CJ.object(["private": .bool(true), "value": .string("local")])
        let values = CJ.array([.object(["token": .string("synthetic"), "name": .string("Anna")]), restricted])
        #expect(try AgentProjection.localResult(values) == .array([visible, restricted]))
        #expect(try AgentProjection.publicResult(values) == .array([visible, .string("[withheld]")]))
        #expect(try AgentProjection.publicResult(.object(["passportNumber": .string("123")])) == .object([:]))
        #expect(try AgentProjection.localResult(.string("验证码：112233")) == .string("[withheld]"))
    }

    @Test func screensDecodedLookupQueriesAndTranslationBeforeMasking() throws {
        let secret = #"{"requests":[{"op":"search_memory","query":"pass\u0077ord=fixture"}]}"#
        #expect(throws: StorageError.self) { try Lookup.parse(secret) }
        let spec = try TranslationSpec(.object([
            "source": .string("en"), "target": .string("de"), "model": .id(UUID()), "destination": .string("cloud"),
            "selection": .array([.string("t0")]), "tone": .string("neutral"), "maxOutputTokens": .int(128),
            "text": .string("Passport number: A1234567")
        ]))
        #expect(throws: StorageError.self) { try TranslationPlan(spec, result: .null, local: false) }
        let local = try TranslationPlan(spec, result: .null, local: true)
        try CloudBoundary.validate(local.context, local: true)
        #expect(throws: StorageError.self) { try CloudBoundary.validate(local.context, local: false) }
    }

    @Test func excludesRestrictedReferencesFromOtherwiseApprovedMessage() throws {
        let raw = "诊断为合成疾病 证件号：TESTQXZ999"
        let base = ModelContext(applicationInstructions: "Answer", currentMessage: .init(role: .user, text: raw))
        try CloudBoundary.validate(base, local: false, approvedMessage: true)
        for value in ["private", raw, "password=fixture"] {
            let context = base.including([.init(.reference, citation: "R1", label: "Other", text: value)],
                                         localOnly: false, removalOrder: [])
            #expect(throws: StorageError.self) {
                try CloudBoundary.validate(context, local: false, approvedMessage: true)
            }
        }
        for message in [ModelMessage(role: .user, text: "private", localOnly: true),
                        ModelMessage(role: .assistant, text: "病历明细 证件号：TESTQXZ999")] {
            let context = ModelContext(applicationInstructions: "Answer", history: [message],
                                       currentMessage: .init(role: .user, text: "safe"))
            #expect(throws: StorageError.self) { try CloudBoundary.validate(context, local: false) }
            try CloudBoundary.validate(context, local: true)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func capturesOnlyTheExplicitlyApprovedReply(lost: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in
            [.init(id: "gpt-test", name: "Fixture"), .init(id: "gpt-second", name: "Other")]
        })
        let device = try await service.pair(code: host.createInvite(), name: "Owner").deviceID
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false), method: .openAIKey, deviceID: device)
        let id = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(id, deviceID: device)
        let model = try #require(enabled.chatModels.first)
        let other = try #require(enabled.chatModels.first { $0.id != model.id })
        let route = try #require(ChatModelRoute(model, in: enabled))
        let second = try #require(ChatModelRoute(other, in: enabled))
        let chat = Chat(title: "Synthetic", role: .task, awaitsAutomaticTitle: true)
        try await service.store.update { $0.app.chats = [chat] }
        let sensitive = "病历明细 synthetic-medical-marker 证件号 TESTQXZ999"
        let grant = SensitiveReplyConsent(text: sensitive, chatID: chat.id, route: route)
        let expired = SensitiveReplyConsent(text: sensitive, chatID: chat.id, route: route,
                                            now: Date().addingTimeInterval(-600))
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            bodies.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            if lost { throw ModelExecutionError.unavailable }
            return HTTPPayload(statusCode: 200, body: Data(#"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Synthetic answer"}]}]}"#.utf8))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let registry = ComponentRegistry(workspace: host.directory)
        @Sendable func send(_ text: String, _ consent: SensitiveReplyConsent?, to target: ChatModelRoute) async throws {
            let input = NewMessage(text: text, modelID: target.modelID, approveCloud: consent == nil,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, expectedRoute: target, sensitiveReply: consent)
            _ = try await service.message(in: chat.id, input: input, deviceID: device)
        }
        // An old host ignores the optional new consent. Its remaining flag
        // must still deny this turn, and the inverse combination also fails.
        for permission in [false, true] {
            let mismatch = NewMessage(text: sensitive, modelID: model.id, approveCloud: permission,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, expectedRoute: route, sensitiveReply: permission ? grant : nil)
            await #expect(throws: (any Error).self) {
                try await service.message(in: chat.id, input: mismatch, deviceID: device)
            }
        }
        await #expect(throws: (any Error).self) { try await send(sensitive, nil, to: route) }
        await #expect(throws: (any Error).self) { try await send("password=synthetic-key", grant, to: route) }
        await #expect(throws: (any Error).self) { try await send(sensitive + " extra", grant, to: route) }
        await #expect(throws: (any Error).self) { try await send(sensitive, grant, to: second) }
        await #expect(throws: (any Error).self) { try await send(sensitive, expired, to: route) }
        #expect(await service.store.snapshot().app.chats[0].messages.isEmpty)
        try await send(sensitive, grant, to: route)
        let claim = try #require(try await service.store.claimQueuedReply())
        let agent = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry)
        if lost {
            try #require(await agent.run() == .waiting)
            let reopened = try await AidesService(host: host)
            _ = try await reopened.resumeTask(claim.run.id, deviceID: device)
            let retry = try #require(try await reopened.store.claimQueuedReply())
            let newGateway = ModelGateway(host: host, store: reopened.store, chatGPT: reopened.chatGPT,
                                          localModels: reopened.localModels, client: client)
            let resumed = AgentRuntime(retry, gateway: newGateway, notifications: ReplyNotifications(), registry: registry)
            #expect(await resumed.run() == .waiting)
            let snapshot = await reopened.store.snapshot()
            #expect(snapshot.context.requests[claim.run.id]?.needsNewApproval == true)
            #expect(snapshot.context.calls.count == 1 && snapshot.context.summaries.isEmpty)
            #expect(bodies.withLock { $0.count } == 1)
            return
        }
        try #require(await agent.run() == .completed)
        await #expect(throws: (any Error).self) { try await send(sensitive, grant, to: route) }
        let state = await service.store.snapshot()
        #expect(state.context.traces[claim.run.id]?.restricted == true)
        #expect(state.context.summaries[claim.run.id] == nil)
        let first = try #require(state.app.chats.first?.messages.first)
        let title = ContextPlan(purpose: .title, input: ChatTitleGeneration.context(for: first), trace: .init())
        let policy = DispatchPolicy(claim: claim, model: model, plan: title, registry: registry)
        await #expect(throws: ApprovalExpired.self) { try await gateway.invoke(policy) }
        try await send("Meet Anna on Friday", nil, to: route)
        let next = try #require(try await service.store.claimQueuedReply())
        let follow = AgentRuntime(next, gateway: gateway, notifications: ReplyNotifications(), registry: registry)
        try #require(await follow.run() == .completed)
        let captured = bodies.withLock { $0 }
        try #require(captured.count == 2)
        #expect(captured[0].contains("synthetic-medical-marker"))
        #expect(!captured[1].contains("synthetic-medical-marker") && captured[1].contains("Meet Anna on Friday"))
        #expect(captured.allSatisfy { !$0.contains("synthetic-key") && !$0.contains("fixture-key") })
    }
}

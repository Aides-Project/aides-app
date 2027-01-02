#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// In a dedicated test process, set AIDES_HOME_RESEARCH_EVIDENCE to a new
/// output directory and filter to this suite. Only our hidden views are drawn.
@MainActor
struct HomeResearchScreensTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_EVIDENCE"] != nil))
    func isolatedResearchWindows() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_EVIDENCE"])
        try #require(path.hasPrefix("/") && !CloudPreviewData.isPreview)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let inputOnly = ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_INPUT_ONLY"] == "1"
        // Dedicated static pass for the choice and cost labels. This does not
        // depend on the accessibility implementation of the editor's picker.
        let separateOnly = ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_SEPARATE_ONLY"] == "1"
        let subagents = separateOnly || ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_SUBAGENTS"] == "1"
        let onlyComparisons = subagents || ProcessInfo.processInfo.environment["AIDES_HOME_RESEARCH_COMPARISONS_ONLY"] == "1"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }

        // Lazy SwiftUI children can evaluate outside the localization task.
        // The language override is volatile and belongs only to this process.
        let arguments = UserDefaults.standard
        let prior = arguments.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { arguments.setVolatileDomain(prior, forName: UserDefaults.argumentDomain) }
        for english in [false, true] {
            let language: AppLanguage = english ? .english : .simplifiedChinese
            var domain = prior
            domain["aides.language"] = language.rawValue
            arguments.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            for compact in [true, false] {
                if inputOnly && !compact { continue }
                if onlyComparisons && !compact && !subagents { continue }
                let suite = "home-research-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                defaults.set(english == compact ? "dark" : "light", forKey: "aides.appearance")
                defaults.set((compact ? DesktopTheme.study : .sunlitIsle).rawValue, forKey: DesktopTheme.preferenceKey)
                defaults.set(compact ? 20 : 13, forKey: DesktopTypography.uiKey)
                defaults.set(compact ? 28 : 16, forKey: DesktopTypography.contentKey)
                let localization = DesktopLocalization(preferences: defaults)
                localization.language = language
                try await DesktopLocalization.$shared.withValue(localization) {
                    if inputOnly {
                        try await exercise(english: english, compact: true, defaults: defaults, in: directory,
                                           legacyInput: true)
                        return
                    }
                    if separateOnly {
                        try await compare(english: english, defaults: defaults, in: directory, subagents: true,
                                          compact: compact, coverage: .both, separate: true)
                        return
                    }
                    if !onlyComparisons {
                        try await exercise(english: english, compact: compact, defaults: defaults, in: directory)
                        if compact {
                            try await exercise(english: english, compact: true, defaults: defaults,
                                               in: directory, cancelAfterConfirmation: true)
                        }
                    }
                    if compact || subagents {
                        try await compare(english: english, defaults: defaults, in: directory, subagents: subagents,
                                          compact: compact)
                        if subagents && compact {
                            try await checks(english: english, defaults: defaults, in: directory)
                            for coverage: HomeComparisonRecord in [.firstOnly, .both] {
                                try await compare(english: english, defaults: defaults, in: directory,
                                                  subagents: true, coverage: coverage)
                            }
                        }
                    }
                }
            }
        }
    }

    private func isolatedWorkspace(_ id: UUID, device: PairedDevice) throws -> Workspace {
        let workspace = Workspace(preview: true)
        // Only install a routing identity. Disable transport before mounting
        // any views so even incidental server requests cannot run.
        let requests = ConnectionRequests(revoked: {})
        requests.invalidate()
        let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53127"),
                                credential: .init(token: "synthetic", deviceID: device.id), requests: requests)
        workspace.previewPeer(peer, cursor: .init(workspaceID: id, generation: UUID(), position: 0))
        try #require(workspace.isPreview && workspace.currentWorkspaceID == id)
        return workspace
    }

    private func exercise(english: Bool, compact: Bool, defaults: UserDefaults, in directory: URL,
                          cancelAfterConfirmation: Bool = false, legacyInput: Bool = false) async throws {
        let id = UUID(), device = PairedDevice(name: "Studio")
        let workspace = try isolatedWorkspace(id, device: device)
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.devices = [device]
        state.revision = 1
        let connection = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        try #require(state.enableCloudConnection(connection) == true)
        let model = try #require(state.chatModels.first)
        let route = try #require(ChatModelRoute(model, in: state))
        try #require(route.credentialRevision == 1)
        let local = ModelProfile(name: "Workspace MLX", kind: .mlx, endpoint: "", model: "test", downloadAvailable: true)
        if compact { state.models.append(local) }
        let title = english ? "Exhibition lighting" : "展览布光"
        let greeting = english ? "Hi, I’m \(title), your personal agent!" : "你好，我是\(title)，你的私人助理！"
        let chat = if compact { Chat(title: title, role: .task) }
            else { Chat.aide(name: title, modelID: model.id, greeting: greeting) }
        state.supportsAide = true
        state.chats = [chat]
        state.chats[0].modelID = model.id
        if cancelAfterConfirmation {
            let area = Area(name: english ? "Gallery" : "展馆", icon: .hammer, sortOrder: 0)
            state.areas = [area]
            state.chats.append(Chat(title: title, role: .task, areaID: area.id))
            let names = ChatReferenceNames(state)
            try #require(names.title(state.chats[0]) != names.title(state.chats[1]))
            try #require(names.title(state.chats[1]).contains(area.name))
        }
        workspace.state = state
        let question = english
            ? "The show opens June 8. Lamp A arrives June 6 and B on June 9. Which leaves a full day for setup?"
            : "6 月 8 日开幕，甲灯 6 日到，乙灯 9 日到。哪款能留出一整天布展？"
        let answer = english
            ? "Lamp A leaves June 7 for setup. Lamp B is due a day after opening. Confirm the delivery time before ordering."
            : "甲灯能留出 6 月 7 日一整天布展。乙灯预计在开幕后一天到达。建议下单前核实到货时刻。"

        let record = privateHistory(english: english)
        var reviewed: HomeResearchReview?
        var confirmations = 0
        func snapshot() -> HomeAgentSnapshot {
            var home = HomeAgentSnapshot(workspaceID: id, revision: workspace.state.revision)
            home.conversations = [record]
            if compact {
                home.settings.modelID = local.id
                home.modelAvailable = true
            }
            home.research = []
            if let review = reviewed, let task = workspace.state.tasks.first, let input = task.inputMessageID {
                let ref = HomeResearchReference(workspaceID: id, taskID: task.id, requestID: review.proposal.requestID)
                home.research = [.init(reference: ref, chatID: chat.id, chatTitle: title,
                    inputMessageID: input, route: route, contextRevision: review.contextRevision,
                    status: task.status, dispatched: true, updatedAt: task.updatedAt,
                    questionTitle: question)]
            }
            return home
        }
        let cancellation = CancellationProbe()
        let research = HomeResearchAPI(preview: { proposal in
            try #require(proposal.workspaceID == id && proposal.question == question)
            try #require(proposal.chatID == chat.id && proposal.modelID == model.id)
            let wire = String(decoding: try AppJSON.encoder().encode(proposal), as: UTF8.self)
            #expect(!wire.contains("FieldNoteD7") && !wire.contains(greeting))
            let review = HomeResearchReview(proposal: proposal, token: UUID(), chatTitle: title, route: route,
                                            contextRevision: 3, preferenceRevision: state.settings.preferenceRevision)
            reviewed = review
            return review
        }, confirm: { review in
            try #require(review == reviewed && confirmations == 0)
            confirmations += 1
            let input = ChatSubmission.messageID(device: device.id, chat: chat.id, request: review.proposal.requestID)
            var run = RunSummary(title: title, chatID: chat.id, modelID: model.id, inputMessageID: input)
            run.status = .running
            workspace.state.chats[0].messages.append(Message(question, role: .user, id: input))
            workspace.state.tasks = [run]
            workspace.state.revision += 1
            return try #require(snapshot().research?.first)
        }, detail: { reference in
            let summary = try #require(snapshot().research?.first)
            try #require(summary.reference == reference)
            return HomeResearchDetail(summary: summary, question: question,
                                      answer: summary.status == .completed ? answer : nil)
        }, cancel: { reference in
            try #require(cancelAfterConfirmation && !cancellation.recorded)
            try #require(reference == snapshot().research?.first?.reference)
            let inspect = try #require(cancellation.inspect)
            try await inspect()
            workspace.state.tasks[0].status = .cancelled
            workspace.state.tasks[0].updatedAt = .now
            workspace.state.revision += 1
            cancellation.recorded = true
            return try #require(snapshot().research?.first)
        })
        let api = HomeAgentAPI(fetch: { snapshot() }, action: { _ in throw CancellationError() },
                               claim: { _ in throw CancellationError() }, research: research)
        workspace.home.connect(workspaceID: id, deviceID: device.id, revision: state.revision, api: api, notices: .disabled)
        defer { workspace.home.disconnect() }
        await workspace.home.refresh()
        try #require(workspace.home.researchLease != nil)

        let reading = HomeAgentReading()
        reading.select(record)
        let draft = reading.research
        let prefix = (english ? "en" : "zh") + (compact ? "-compact-" : "-wide-")
        func showActions(_ step: String, open: Bool) async throws {
            // Exercise the pinned chat's actual command content separately
            // from the system menu. No popover or live sheet is ordered in.
            let commands = VStack {
                AideActions(workspace: workspace, reading: reading,
                            settings: { Issue.record("Unexpected settings navigation") })
            }
            let actions = mount(commands, size: NSSize(width: compact ? 390 : 620, height: 310), defaults: defaults)
            defer { actions.close() }
            try await capture(actions, in: directory, name: prefix + step, control: "home-research")
            try #require(control("home-research", in: actions, press: open, enabled: true))
            #expect(!reading.presented && reading.conversation(in: snapshot()) == record)
        }
        if !cancelAfterConfirmation && !legacyInput {
            try await showActions("actions", open: true)
        } else { draft.show(in: workspace) }

        // Mount the production sheet separately so AppKit never orders it in.
        try #require(draft.presented && draft.question.isEmpty)
        draft.question = question
        draft.chatID = chat.id
        draft.modelID = model.id
        let size = compact ? NSSize(width: 390, height: 455) : NSSize(width: 620, height: 640)
        let destination = DestinationProbe()
        let content = HomeResearchSheet(workspace: workspace, draft: draft)
            .environment(\.chatMessageNavigation, ChatMessageNavigation { destination.opened.append($0) })
        let sheet = mount(content, size: size, defaults: defaults)
        defer { sheet.close() }
        func save(_ step: String, _ control: String) async throws {
            try await capture(sheet, in: directory, name: prefix + step, control: "home-research-" + control)
        }
        if legacyInput {
            workspace.state.inputPolicyVersion = nil
            try await save("legacy-input", "input-policy")
            #expect(!draft.canPrepare(in: workspace))
            await draft.prepare(in: workspace)
            #expect(draft.question == question && reviewed == nil && confirmations == 0)
            return
        }
        if cancelAfterConfirmation {
            // Same title in two scopes. Changing the picker selection cannot
            // prepare, approve or re-route an earlier preview.
            draft.chatID = state.chats[1].id
            try await save("other-chat", "chat")
            try #require(draft.canPrepare(in: workspace) && reviewed == nil)
            draft.chatID = chat.id
            try await save("selected-chat", "chat")
        } else {
            try await save("question", "preview")
        }
        try #require(reviewed == nil && confirmations == 0 && draft.canPrepare(in: workspace))
        try #require(control("home-research-preview", in: sheet, press: true))
        try await waitFor { draft.review != nil }
        let review = try #require(draft.review)
        try await save(cancelAfterConfirmation ? "same-title-preview" : "preview", "confirm")
        try #require(reviewed == review && confirmations == 0 && draft.canConfirm(review, in: workspace))
        try #require(control("home-research-confirm", in: sheet, press: true))
        try await waitFor { draft.selected(in: workspace) != nil && !draft.busy }
        let task = try #require(draft.selected(in: workspace))
        try #require(task.status == .running && confirmations == 1)
        if cancelAfterConfirmation {
            // Enter the same handler as the destructive confirmation button,
            // without ordering an AppKit alert or sending keys to the user.
            cancellation.inspect = {
                try #require(draft.cancelling && draft.selected(in: workspace)?.status == .running)
                try await save("cancelling", "progress")
            }
            defer { cancellation.inspect = nil }
            await draft.cancel(task.reference, in: workspace)
            try #require(cancellation.recorded && !draft.cancelling && confirmations == 1)
            try #require(draft.selected(in: workspace)?.status == .cancelled)
            try await save("cancelled", "open")
            #expect(!control("home-research-cancel", in: sheet))
            #expect(workspace.state.chats[1].messages.isEmpty && task.chatID == chat.id)
            #expect(reading.conversation(in: snapshot()) == record && draft.report(in: workspace)?.answer == nil)
            return
        }
        try await save("running", "cancel")
        try #require(draft.report(in: workspace)?.question == question)
        try #require(control("home-research-close", in: sheet, press: true))
        try await waitFor { !draft.presented }
        try await showActions("actions-running", open: false)
        #expect(!draft.presented && confirmations == 1)

        workspace.state.tasks[0].status = .completed
        workspace.state.tasks[0].updatedAt = .now
        workspace.state.chats[0].messages.append(Message(answer, role: .assistant, id: task.id))
        workspace.state.revision += 1
        await workspace.home.refresh()
        draft.show(in: workspace)
        try #require(draft.page == .list && draft.report(in: workspace) == nil)
        try await save("tasks", "detail-" + task.id.uuidString)
        try #require(control("home-research-detail-" + task.id.uuidString, in: sheet, press: true))
        try await waitFor { draft.report(in: workspace)?.answer == answer }
        try await save("report", "open")
        try #require(draft.report(in: workspace)?.answer == answer)
        let original = try #require(task.original(in: workspace.state))
        try #require(destination.opened.isEmpty)
        try #require(control("home-research-open", in: sheet, press: true))
        try await waitFor { !destination.opened.isEmpty }
        #expect(destination.opened == [original])
        if !compact {
            let aide = try #require(workspace.state.aideChat)
            #expect(aide.id == chat.id && aide.messages.map(\.text) == [greeting, question, answer])
            #expect(!snapshot().modelAvailable && snapshot().settings.modelID == nil)
        }
        #expect(reading.conversation(in: snapshot()) == record && confirmations == 1 && workspace.state.metrics.requests == 0)
    }

    private func privateHistory(english: Bool) -> HomeAgentConversation {
        var record = HomeAgentConversation()
        record.turns = [.init(question: english ? "Earlier status" : "之前的进展",
                              answer: english ? "Private note FieldNoteD7" : "私人记录 FieldNoteD7")]
        return record
    }

    /// The two messages have identical titles and opening lines. The dates
    /// at the very end decide which quote can meet the deadline.
    private func compare(english: Bool, defaults: UserDefaults, in directory: URL, subagents: Bool,
                         compact: Bool = true, coverage: HomeComparisonRecord = .solo,
                         separate: Bool = false) async throws {
        let requestCount = separate ? 3 : coverage == .solo ? 2 : 4
        let id = UUID(), device = PairedDevice(name: "Studio")
        let workspace = try isolatedWorkspace(id, device: device)
        let question = english ? "Which quote leaves a full day to set up before June 8?"
                               : "6 月 8 日开幕，哪份报价能给布展留出一整天？"
        let query = english ? "lamps" : "展灯"
        let opening = english
            ? "The quote covers six lamps, stands and delivery to the main hall. Allow one full day for setup. Final delivery date"
            : "这份报价包括六盏展灯、配套支架和送货入馆的费用。收货后需要一整天完成布展。供应商最后确认的到货日期为"
        let answer = english ? "The first quote leaves June 7 for setup. The second arrives on opening day."
                             : "第一份报价给布展留出了 6 月 7 日一整天。第二份要到开幕当天才到货。"
        let target = Chat(title: english ? "Opening day" : "开幕筹备", role: .task)
        var state = AppState()
        state.inputPolicyVersion = AppState.currentInputPolicy
        state.revision = 10
        state.devices = [device]
        state.chats = [target]
        let connection = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        try #require(state.enableCloudConnection(connection) == true)
        let model = try #require(state.chatModels.first)
        let route = try #require(ChatModelRoute(model, in: state))
        let area = Area(name: english ? "Gallery" : "展馆", icon: .hammer, sortOrder: 0)
        state.areas = [area]
        var examples = [HomeResearchMaterial]()
        for index in 0..<2 {
            var chat = Chat(title: english ? "Lighting quote" : "照明报价",
                            role: .task, areaID: index == 0 ? nil : area.id)
            let suffix = english ? " June \(6 + index * 2)." : " 6 月 \(6 + index * 2) 日。"
            let message = Message(opening + suffix, role: .user)
            chat.messages = [message]
            state.chats.append(chat)
            var source = WorkspaceSource(workspace: id, area: chat.areaID, chat: chat.id, kind: .message,
                id: message.id, version: 7 + index, position: MessageRole.user.rawValue,
                fingerprint: "synthetic-\(index)", localOnly: false)
            source.signature = "synthetic-\(index)"
            examples.append(.init(source: source, title: chat.title, text: message.text))
        }
        let materials = examples
        workspace.state = state
        var visible = true
        var searches = 0
        var previews = [HomeResearchReview]()
        var accepted = [HomeResearchSummary]()
        let record = privateHistory(english: english)
        let previewProbe = PreviewProbe()
        func snapshot() -> HomeAgentSnapshot {
            var home = HomeAgentSnapshot(workspaceID: id, revision: workspace.state.revision + (visible ? 0 : 1))
            home.conversations = [record]
            home.researchComparison = true
            if subagents { home.researchSubagentVersion = ComparisonDelivery.reviewVersion }
            if separate && previewProbe.canCheckSeparately { home.researchSeparateChecks = true }
            home.research = visible ? accepted : []
            return home
        }
        var research = HomeResearchAPI(preview: { _ in
            Issue.record("Unexpected standalone preview")
            throw CancellationError()
        }, confirm: { _ in
            Issue.record("Unexpected standalone submission")
            throw CancellationError()
        }, detail: { reference in
            let summary = try #require(snapshot().research?.first)
            try #require(summary.reference == reference)
            var detail = HomeResearchDetail(summary: summary, question: previewProbe.acceptedQuestion ?? question,
                                            answer: answer, materials: materials)
            detail.comparisonRecord = subagents ? coverage : .direct
            return detail
        }, cancel: { _ in throw CancellationError() }, search: { input in
            try #require(input.query == query && input.modelID == model.id)
            try #require(input.chatID == target.id && input.workspaceID == id)
            searches += 1
            return visible ? materials : []
        }, comparePreview: { input in
            try #require(visible && input.chatID == target.id)
            if let refusal = previewProbe.legacyRefusal {
                try #require(input.subagents == .v2 && input.delivery != nil)
                throw refusal
            }
            if input.subagents != nil {
                let delivery = try #require(input.delivery)
                #expect(delivery.question(for: .answer) == input.question)
                #expect(delivery.conditions.map(\.text) == [question])
                #expect(!delivery.question(for: .planning).contains(question))
                let encoded = String(decoding: try AppJSON.encoder().encode(input), as: UTF8.self)
                #expect(!encoded.contains("Birch82") && !encoded.contains("白桦82"))
            } else { #expect(input.delivery == nil && input.question == question) }
            if previewProbe.additional && input.subagents == .v2 {
                throw ServerError.response(status: 422, message: "Separate the shared question from additional material before using comparison subtasks.")
            }
            if previewProbe.clarify && input.subagents == .v2 {
                throw ServerError.response(status: 422, message: "Check whether the question allows subtasks before comparing these messages.")
            }
            try #require(input.sources == materials.map(\.source) && input.modelID == model.id)
            let review = HomeResearchReview(proposal: input, token: UUID(), chatTitle: target.title,
                route: route, contextRevision: workspace.state.revision,
                preferenceRevision: workspace.state.settings.preferenceRevision, materials: materials)
            previews.append(review)
            return review
        }, compareConfirm: { review in
            try #require(visible && review == previews.last && accepted.isEmpty)
            try #require(review.proposal.subagents == (subagents ? .v2 : nil))
            if separate { try #require(review.proposal.delivery?.separateChecks == true) }
            let request = review.proposal.requestID
            let question = review.proposal.question
            previewProbe.acceptedQuestion = question
            let input = ChatSubmission.messageID(device: device.id, chat: target.id, request: request)
            var task = RunSummary(title: question, chatID: target.id, modelID: model.id, inputMessageID: input)
            task.status = .completed
            workspace.state.tasks = [task]
            workspace.state.chats[0].messages = [Message(question, role: .user, id: input),
                                                  Message(answer, role: .assistant, id: task.id)]
            workspace.state.revision += 1
            let reference = HomeResearchReference(workspaceID: id, taskID: task.id, requestID: request)
            let summary = HomeResearchSummary(reference: reference, chatID: target.id, chatTitle: target.title,
                inputMessageID: input, route: route, contextRevision: review.contextRevision,
                status: .completed, dispatched: true, updatedAt: task.updatedAt, questionTitle: question,
                subagents: review.proposal.subagents, requestsSent: subagents ? requestCount : nil)
            accepted.append(summary)
            return summary
        })
        if subagents {
            research.subagentPreview = research.comparePreview
            research.subagentConfirm = research.compareConfirm
            research.compareConfirm = nil
        }
        let api = HomeAgentAPI(fetch: { snapshot() }, action: { _ in throw CancellationError() },
                               claim: { _ in throw CancellationError() }, research: research)
        workspace.home.connect(workspaceID: id, deviceID: device.id, revision: state.revision, api: api, notices: .disabled)
        defer { workspace.home.disconnect() }
        await workspace.home.refresh()

        let reader = HomeAgentReading()
        reader.select(record)
        let draft = reader.research
        draft.show(in: workspace)
        draft.question = question
        draft.chatID = target.id
        draft.modelID = model.id
        let destination = DestinationProbe()
        let content = HomeResearchSheet(workspace: workspace, draft: draft)
            .environment(\.chatMessageNavigation, ChatMessageNavigation { destination.opened.append($0) })
        let size = compact ? NSSize(width: 390, height: 455) : NSSize(width: 620, height: 560)
        let sheet = mount(content, size: size, defaults: defaults)
        defer { sheet.close() }
        if separate {
            let prefix = (english ? "en-" : "zh-") + (compact ? "compact-" : "wide-") + "separate-"
            func snapshotMode(_ name: String, _ control: String) async throws {
                try await capture(sheet, in: directory, name: prefix + name, control: "home-research-" + control)
            }
            draft.setComparing(true, in: workspace)
            draft.query = query
            await draft.search(in: workspace)
            for item in materials { draft.toggle(item, in: workspace) }
            try #require(draft.selection(in: workspace) == materials && draft.separateChecksAvailable(in: workspace))
            await draft.prepare(in: workspace)
            try #require(draft.review?.proposal.delivery == nil && draft.review != nil)
            try await snapshotMode("direct", "review-cost")
            draft.edit()
            if ProcessInfo.processInfo.environment["AIDES_COMPARISON_COPIES"] == "1" {
                let repeated = english ? "June 6." : "6 月 6 日。"
                draft.question = question + "\n" + repeated
                draft.setSubagents(true, in: workspace)
                var local = try #require(draft.comparisonDraft)
                try #require(local.choices.count == 2)
                local.choices = [.checksAndMain, .withheld]
                draft.updateComparisonDraft(local, id: draft.sharingID, in: workspace)
                try #require(local.otherCopies.first?.originals == [1] && !draft.canPrepare(in: workspace))
                try await snapshotMode("copy-pending", "usage")
                await draft.prepare(in: workspace)
                try #require(draft.review == nil)
                try #require(control("comparison-copy-location", in: sheet, press: true, enabled: true))
                try await Task.sleep(for: .milliseconds(250))
                try await capture(sheet, in: directory, name: prefix + "copy-location", control: "comparison-copy-approval")
                try #require(draft.review == nil && !draft.canPrepare(in: workspace))
                try #require(control("comparison-copy-approval", in: sheet, press: true, enabled: true))
                try await waitFor { draft.canPrepare(in: workspace) }
                try #require(draft.review == nil && draft.comparisonDraft?.copiesApproved == true)
                try await snapshotMode("duplicate-editor", "usage")
                await draft.prepare(in: workspace)
                let prior = try #require(draft.review)
                try #require(prior.proposal.delivery?.conditions.count == 1)
                #expect(!prior.proposal.question.contains(repeated) && prior.materials?.first?.text.contains(repeated) == true)
                try await snapshotMode("duplicate-review", "review-cost")
                draft.edit()
                draft.question = question
                await draft.confirm(prior, in: workspace)
                #expect(accepted.isEmpty && draft.review == nil)
            }
            draft.setSubagents(true, in: workspace)
            var consent = try #require(draft.comparisonDraft)
            consent.shareAll()
            draft.updateComparisonDraft(consent, id: draft.sharingID, in: workspace)
            await draft.prepare(in: workspace)
            try #require(draft.review?.proposal.delivery?.separateChecks == false)
            try await snapshotMode("automatic", "scope")
            draft.edit(keepingSubagents: true)
            consent.separateChecks = true
            draft.updateComparisonDraft(consent, id: draft.sharingID, in: workspace)
            try #require(draft.canPrepare(in: workspace) && draft.selection(in: workspace) == materials)
            try await snapshotMode("editor", "usage")
            await draft.prepare(in: workspace)
            let stale = try #require(draft.review)
            try #require(stale.proposal.delivery?.separateChecks == true)
            try await snapshotMode("review", "review-cost")
            previewProbe.canCheckSeparately = false
            await workspace.home.refresh()
            draft.recover(in: workspace)
            try #require(!draft.canConfirm(stale, in: workspace) && draft.needsCheckChoice)
            try await snapshotMode("withdrawn", "use-automatic")
            #expect(control("home-research-check-choice-notice", in: sheet))
            #expect(!control("home-research-preview", in: sheet, enabled: true))
            #expect(draft.comparisonDraft == consent && draft.selection(in: workspace) == materials)
            #expect(accepted.isEmpty && previews.last == stale)
            previewProbe.canCheckSeparately = true
            await workspace.home.refresh()
            draft.recover(in: workspace)
            try #require(!draft.canPrepare(in: workspace) && accepted.isEmpty)
            draft.chooseChecks(separately: true, in: workspace)
            try #require(draft.comparisonDraft == consent && draft.selection(in: workspace) == materials)
            await draft.prepare(in: workspace)
            let current = try #require(draft.review)
            try #require(current.token != stale.token && current.proposal.delivery == stale.proposal.delivery)
            await draft.confirm(current, in: workspace)
            try await waitFor { draft.report(in: workspace)?.answer == answer && !draft.busy }
            try #require(accepted.count == 1 && accepted.first?.requestsSent == 3)
            try await snapshotMode("report", "requests")
            return
        }
        func save(_ name: String, _ button: String) async throws {
            if coverage != .solo {
                if name == "report" {
                    let prefix = english ? "en-compact-report-" : "zh-compact-report-"
                    try await capture(sheet, in: directory, name: prefix + coverage.rawValue,
                                      control: "home-research-" + button)
                }
                return
            }
            if subagents && !["two", "direct", "enabled", "preview", "expired", "report", "conflict", "local",
                              "directBlocked", "extra", "privateTeam", "privateDirect", "planningScope", "withheld", "scoped"].contains(name) { return }
            let prefix = (english ? "en-" : "zh-") + (compact ? "compact-" : "wide-") + "compare-"
            try await capture(sheet, in: directory, name: prefix + name, control: "home-research-" + button)
        }
        func press(_ button: String, at site: Testing.SourceLocation = #_sourceLocation) async throws {
            let id = "home-research-" + button
            try await waitFor({ control(id, in: sheet, enabled: true) }, at: site)
            try #require(control(id, in: sheet, press: true), "Couldn't press \(id)", sourceLocation: site)
        }
        func shareAll(at site: Testing.SourceLocation = #_sourceLocation) async throws {
            let key = "comparison-scope-share-all"
            try await waitFor({ control(key, in: sheet, enabled: true) }, at: site)
            try #require(control(key, in: sheet, press: true), sourceLocation: site)
            try await waitFor({ draft.canPrepare(in: workspace) && draft.comparisonDraft?.delivery != nil }, at: site)
        }
        func search(at site: Testing.SourceLocation = #_sourceLocation) async throws {
            // Changing the page replaces the scroll view. Wait for its
            // controls before editing the synthetic search, even in runs
            // without an intermediate screenshot to force window layout.
            try await waitFor({
                sheet.contentView?.layoutSubtreeIfNeeded()
                return draft.selection(in: workspace).count < 2 &&
                    control("home-research-selection-count", in: sheet) &&
                    control("home-research-query", in: sheet)
            }, at: site)
            let start = searches
            draft.query = query
            try await waitFor({
                sheet.contentView?.layoutSubtreeIfNeeded()
                return draft.canSearch(in: workspace) &&
                    control("home-research-search", in: sheet, enabled: true)
            }, at: site)
            try await press("search", at: site)
            try await waitFor({ searches == start + 1 && draft.candidates(in: workspace) == materials }, at: site)
        }
        func choose(_ index: Int) async throws {
            let item = materials[index]
            try await press("choose-" + item.source.id.uuidString)
            try await waitFor { draft.selection(in: workspace).contains(item) }
        }
        try #require(!draft.comparing && draft.canPrepare(in: workspace))
        try await save("question", "compare")
        try await press("compare")
        try await waitFor { draft.comparing }
        try #require(searches == 0 && !draft.canPrepare(in: workspace))
        try await search()
        try await save("search", "selection-count")
        try await press("expand-" + materials[0].source.id.uuidString)
        try await save("expanded", "selection-count")
        try await choose(0)
        try #require(!draft.canPrepare(in: workspace))
        try await save("one", "remove-0")
        try await choose(1)
        try await save("two", "remove-1")
        if subagents { #expect(control("home-research-usage", in: sheet)) }
        try #require(draft.selection(in: workspace) == materials && draft.canPrepare(in: workspace))
        try await press("remove-0")
        try await waitFor { draft.selection(in: workspace) == [materials[1]] }
        try await save("removed", "remove-0")
        try #require(!draft.canPrepare(in: workspace))
        try await press("stop-comparison")
        try await waitFor { !draft.comparing }
        try #require(draft.question == question && draft.selection(in: workspace).isEmpty && previews.isEmpty)
        try await press("compare")
        try await waitFor { draft.comparing }
        try await search()
        try await choose(0)
        try await choose(1)
        try await press("edit-question")
        try await waitFor { control("home-research-compare", in: sheet) }
        try #require(draft.comparing && draft.selection(in: workspace) == materials)
        try await press("compare")
        try await waitFor { control("home-research-selection-count", in: sheet) }
        if subagents {
            try #require(draft.subagents == nil)
            try await press("preview")
            try await waitFor { draft.review != nil }
            try #require(draft.review?.proposal.subagents == nil && accepted.isEmpty)
            try await save("direct", "confirm")
            #expect(control("home-research-reviewed-question", in: sheet))
            #expect(control("home-research-scope", in: sheet))
            try await press("back")
            try await press("subagents")
            try await waitFor { draft.subagents == .v2 }
            #expect(!draft.canPrepare(in: workspace) && draft.comparisonDraft?.delivery == nil)
            try await save("enabled", "subagents")
            if coverage == .solo {
                let count = previews.count
                draft.question = english ? "Only use a local model for this request." : "只在本地模型处理下列信息，不要请求云模型。"
                try await press("subagents")
                try await waitFor { draft.subagents == .v2 }
                try await shareAll()
                previewProbe.legacyRefusal = .response(status: 400, message: "Select a local model to process this message.")
                try await press("preview")
                try await waitFor { draft.localDeliveryConflict && !draft.busy }
                previewProbe.legacyRefusal = nil
                try await save("local", "subagents")
                try await press("subagents")
                try await waitFor { draft.subagents == nil && draft.localDeliveryConflict }
                try await save("directBlocked", "subagents")
                try #require(!draft.canPrepare(in: workspace) && previews.count == count && accepted.isEmpty)
                draft.question = question + "\n" + (english ? "This note is for the first reviewer only. Birch."
                                                          : "补充只给第一位助手看。标记是白桦。")
                try await press("subagents")
                try await waitFor { draft.subagents == .v2 }
                try await shareAll()
                previewProbe.legacyRefusal = .response(status: 422, message: "Remove restricted notes before comparing these messages.")
                try await press("preview")
                try await waitFor { draft.audienceConflict && !draft.busy }
                previewProbe.legacyRefusal = nil
                try await save("privateTeam", "comparison-warning")
                #expect(!control("home-research-preview", in: sheet, enabled: true))
                try await press("subagents")
                try await waitFor { draft.subagents == nil && draft.audienceConflict }
                try await save("privateDirect", "comparison-warning")
                try #require(!draft.canPrepare(in: workspace) && previews.count == count && accepted.isEmpty)
                try #require(draft.selection(in: workspace) == materials)
                try await press("edit-question")
                try await waitFor { control("home-research-compare", in: sheet) }
                draft.question = question
                if draft.needsSharingChoice { try await press("use-direct") }
                try await waitFor { draft.canPrepare(in: workspace) && !draft.audienceConflict }
                try await press("compare")
                try await waitFor { control("home-research-selection-count", in: sheet) }
                draft.question = question + (english ? " Keep this note hidden from the planner." : " 分派时请勿附带本条备注。")
                try await press("subagents")
                try await waitFor { draft.comparisonDraft != nil }
                var noPlan = try #require(draft.comparisonDraft)
                for index in noPlan.choices.indices { noPlan.choices[index] = .checksAndMain }
                draft.updateComparisonDraft(noPlan, id: draft.sharingID, in: workspace)
                try await waitFor { draft.canPrepare(in: workspace) }
                try await save("planningScope", "subagents")
                try await press("subagents")
                try await waitFor { draft.subagents == nil && !draft.delegationConflict }
                if draft.needsSharingChoice { try await press("use-direct") }
                try await waitFor { draft.canPrepare(in: workspace) }
                try #require(previews.count == count && accepted.isEmpty)
                draft.question = question
                previewProbe.additional = true
                try await press("subagents")
                try await shareAll()
                try await press("preview")
                try await waitFor { draft.delegationConflict && !draft.busy }
                try await save("extra", "subagents")
                try #require(!draft.canPrepare(in: workspace) && previews.count == count && accepted.isEmpty)
                try await press("subagents")
                try await waitFor { draft.subagents == nil && !draft.delegationConflict }
                previewProbe.additional = false
                try await press("subagents")
                try await waitFor { draft.subagents == .v2 }
                previewProbe.clarify = true
                try await shareAll()
                try await press("preview")
                try await waitFor { draft.delegationConflict && !draft.busy }
                try #require(draft.selection(in: workspace) == materials && draft.subagents == .v2)
                try await save("conflict", "subagents")
                try await press("subagents")
                try await waitFor { !draft.delegationConflict && draft.subagents == nil }
                try #require(draft.failure == nil && draft.review == nil && accepted.isEmpty)
                previewProbe.clarify = false
                let original = question + "\n\n" + (english ? "Birch82." : "白桦82。")
                draft.question = original
                try await press("subagents")
                try await shareAll()
                var parts = try #require(draft.comparisonDraft)
                try #require(parts.choices.count >= 2)
                let last = parts.choices.count - 1
                parts.choices[last] = .withheld
                draft.updateComparisonDraft(parts, id: draft.sharingID, in: workspace)
                try #require(parts.hasWithheld && draft.canPrepare(in: workspace))
                try await press("preview")
                try await waitFor { draft.review != nil }
                try await save("withheld", "confirm")
                #expect(control("home-research-withheld", in: sheet))
                #expect(draft.review?.proposal.delivery?.conditions.map(\.text) == [question])
                try await press("back")
                try await press("subagents")
                try await waitFor { draft.needsSharingChoice && draft.subagents == nil }
                #expect(!control("home-research-preview", in: sheet, enabled: true))
                #expect(!draft.canPrepare(in: workspace) && draft.question == original)
                #expect(previews.count == count + 1 && accepted.isEmpty)
                draft.question = question
                try await press("subagents")
                try await waitFor { draft.subagents == .v2 }
            }
            #expect(control("home-research-usage", in: sheet))
            try await shareAll()
            try await save("scoped", "preview")
        }
        try await press("preview")
        try await waitFor { draft.review != nil }
        let stale = try #require(draft.review)
        try #require(stale.proposal.subagents == (subagents ? .v2 : nil))
        try await save("preview", "confirm")
        #expect(control(subagents ? "comparison-scope-preview" : "home-research-reviewed-question", in: sheet))
        #expect(control("home-research-scope", in: sheet))
        try #require(draft.canConfirm(stale, in: workspace) && accepted.isEmpty)
        // Remove permission while the review is visible. The ordinary chats
        // still contain both originals. The Home sheet must not show them.
        visible = false
        workspace.state.revision += 1
        await workspace.home.refresh()
        try await waitFor { draft.review == nil && draft.failure != nil }
        try #require(!draft.canConfirm(stale, in: workspace) && !draft.canPrepare(in: workspace))
        try #require(draft.comparing && draft.selection(in: workspace).isEmpty && draft.question == question)
        try await save("expired", "search")
        #expect(!control("home-research-confirm", in: sheet))
        #expect(!control("home-research-remove-0", in: sheet))
        #expect(!control("home-research-reviewed-question", in: sheet))
        #expect(!control("comparison-scope-preview", in: sheet))

        visible = true
        workspace.state.revision += 1
        await workspace.home.refresh()
        try #require(draft.selection(in: workspace).isEmpty && accepted.isEmpty)
        try await search()
        try await choose(0)
        try await choose(1)
        if subagents {
            try #require(draft.subagents == nil && draft.needsSharingChoice && !draft.canPrepare(in: workspace))
            try await press("subagents")
            try await waitFor { draft.subagents == .v2 }
            try await shareAll()
        }
        try await press("preview")
        try await waitFor { draft.review != nil }
        let expectedPreviews = !subagents ? 2 : coverage == .solo ? 4 : 3
        try #require(previews.count == expectedPreviews && draft.review?.token != stale.token)
        try await press("confirm")
        try await waitFor { draft.report(in: workspace)?.answer == answer && !draft.busy }
        try #require(accepted.count == 1 && draft.report(in: workspace)?.materials == materials)
        try await save("report", "source-0")
        if subagents {
            #expect(accepted.first?.requestsSent == requestCount)
            #expect(control("home-research-requests", in: sheet))
            #expect(!control("stop-subagent-1", in: sheet))
        }
        let task = try #require(accepted.first)
        for (index, item) in materials.enumerated() {
            let chat = try #require(item.source.chat)
            try await press("source-\(index)")
            try await waitFor { destination.opened.count == index + 1 }
            try #require(destination.opened.last == .init(chat: chat, message: item.source.id))
            try #require(!draft.presented)
            draft.show(in: workspace)
            try await press("detail-" + task.id.uuidString)
            try await waitFor { draft.report(in: workspace)?.materials == materials }
        }
        // The next link was current at render time. A fresh host check
        // withdraws its source before navigation can use the cached link.
        visible = false
        try await press("source-1")
        try await waitFor { draft.selected(in: workspace) == nil && !draft.busy }
        try await save("withdrawn", "close")
        #expect(!control("home-research-source-0", in: sheet) && !control("home-research-answer", in: sheet))
        #expect(destination.opened.count == 2 && accepted.count == 1)
        #expect(reader.conversation(in: snapshot()) == record && workspace.state.metrics.requests == 0)
    }

    /// Preview workspaces cannot transmit cancellation. Use the same rows and
    /// native buttons with a synthetic receiver and an explicit host response.
    private func checks(english: Bool, defaults: UserDefaults, in directory: URL) async throws {
        let prefix = english ? "en-compact-checks-" : "zh-compact-checks-"
        let size = NSSize(width: 390, height: 455)
        var first = SubagentProgress(id: UUID(), ordinal: 1, local: false, source: .document, sourceOrdinal: 2)
        var second = SubagentProgress(id: UUID(), ordinal: 2, local: false, source: .document, sourceOrdinal: 1)
        first.start(at: Date.now.addingTimeInterval(-4))
        second.start(at: Date.now.addingTimeInterval(-3))
        var stopped = [UUID]()
        let view = HomeResearchChecks(agents: [first, second], running: true) { stopped.append($0.id) }
        let sheet = mount(view.padding(20), size: size, defaults: defaults)
        defer { sheet.close() }
        try await capture(sheet, in: directory, name: prefix + "running", control: "stop-subagent-2")
        try #require(control("stop-subagent-1", in: sheet, press: true, enabled: true))
        try await waitFor { stopped == [first.id] }
        let pending = HomeResearchChecks(agents: [first, second], running: true, stopping: [first.id]) {
            stopped.append($0.id)
        }
        let waiting = mount(pending.padding(20), size: size, defaults: defaults)
        defer { waiting.close() }
        try await capture(waiting, in: directory, name: prefix + "stopping", control: "stop-subagent-1")
        #expect(!control("stop-subagent-1", in: waiting, enabled: true))
        #expect(control("stop-subagent-2", in: waiting, enabled: true))
        #expect(!control("home-research-both-originals", in: waiting))
        first.finish(.cancelled, at: .now, sentToCloud: true)
        let partial = HomeResearchChecks(agents: [first, second], running: true) { stopped.append($0.id) }
        let remaining = mount(partial.padding(20), size: size, defaults: defaults)
        defer { remaining.close() }
        try await capture(remaining, in: directory, name: prefix + "one-stopped", control: "home-research-both-originals")
        #expect(!control("stop-subagent-1", in: remaining))
        #expect(control("stop-subagent-2", in: remaining, enabled: true))
        #expect(!control("home-research-generating", in: remaining))
        second.finish(.completed, at: .now)
        let done = HomeResearchChecks(agents: [first, second], running: true) { stopped.append($0.id) }
        let final = mount(done.padding(20), size: size, defaults: defaults)
        defer { final.close() }
        try await capture(final, in: directory, name: prefix + "generating", control: "home-research-generating")
        #expect(control("home-research-both-originals", in: final))
        #expect(!control("stop-subagent-1", in: final) && !control("stop-subagent-2", in: final))
        #expect(stopped == [first.id])
    }

    @MainActor private final class PreviewProbe {
        var legacyRefusal: ServerError?
        var clarify = false
        var additional = false
        var acceptedQuestion: String?
        var canCheckSeparately = true
    }

    @MainActor private final class CancellationProbe {
        var inspect: (@MainActor () async throws -> Void)?
        var recorded = false
    }

    @MainActor private final class DestinationProbe {
        var opened = [HandoffNotice.Destination]()
    }

    private func waitFor(_ ready: () -> Bool, at site: Testing.SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<40 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(ready(), sourceLocation: site)
    }

    private func mount<V: View>(_ view: V, size: NSSize, defaults: UserDefaults) -> NSWindow {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .desktopWindowStyle().defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    private func capture(_ window: NSWindow, in directory: URL, name: String, control: String) async throws {
        let host = try #require(window.contentView)
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        func save(_ suffix: String) throws {
            try #require(!window.isVisible)
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: name + suffix + ".png"), options: .withoutOverwriting)
        }
        try save("")
        // Show the unmodified first viewport as well as the lower controls,
        // route or report when necessary. Do not scroll the editor itself.
        func body(in node: NSView) -> NSScrollView? {
            if let scroll = node as? NSScrollView, let document = scroll.documentView,
               !(document is NSTextView), scroll.bounds.width > 300,
               document.bounds.height > scroll.contentView.bounds.height + 2 { return scroll }
            for child in node.subviews {
                if let found = body(in: child) { return found }
            }
            return nil
        }
        if control != "home-research", let scroll = body(in: host), let document = scroll.documentView {
            let clip = scroll.contentView
            let previous = clip.bounds.origin
            try #require(clip.bounds.height > 0)
            let end = document.bounds.maxY - clip.bounds.height
            let steps = min(14, max(1, Int(ceil(end / (clip.bounds.height * 0.9)))))
            for index in 1...steps {
                let offset = end * CGFloat(index) / CGFloat(steps)
                clip.scroll(to: .init(x: 0, y: offset))
                scroll.reflectScrolledClipView(clip)
                try await Task.sleep(for: .milliseconds(120))
                host.layoutSubtreeIfNeeded()
                #expect(abs(clip.bounds.minY - offset) < 2)
                try save(index == steps ? "-lower" : "-more-\(index)")
            }
            clip.scroll(to: previous)
            scroll.reflectScrolledClipView(clip)
        }
        for _ in 0..<12 {
            if self.control(control, in: window) { return }
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        #expect(self.control(control, in: window, diagnose: true), "Missing \(control) in \(name)")
    }

    private func control(_ id: String, in window: NSWindow, press: Bool = false, diagnose: Bool = false, enabled: Bool = false) -> Bool {
        guard let host = window.contentView else { return false }
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var pending = [host as AnyObject]
        var seen = Set<ObjectIdentifier>()
        while let node = pending.popLast(), seen.count < 1000 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if diagnose {
                print("Synthetic research control", String(describing: type(of: node)),
                      node.accessibilityIdentifier?() ?? "-", node.accessibilityLabel?() ?? "-")
            }
            if node.accessibilityIdentifier?() == id, !enabled || node.isAccessibilityEnabled?() != false,
               !press || node.accessibilityPerformPress?() == true { return true }
            pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return false
    }
}
#endif

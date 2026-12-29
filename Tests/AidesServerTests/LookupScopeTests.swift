import AidesCore
import AidesExecution
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct LookupScopeTests {
    @Test(arguments: [
        ("Use this line only when computing the total.", true),
        ("Apply this text solely while comparing dates.", true),
        ("Use this line only for the whole answer.", false),
        ("Use only this passage when comparing dates.", false),
        ("Use this line only when considering this message only.", false),
        ("Use this line only when computing prices. Use just this message.", false),
        ("Use this line only while comparing dates, rely only on this passage.", false)
    ])
    func aPurposeIsNotAnExclusiveSelection(_ instruction: String, _ purpose: Bool) {
        let scope = LookupScope(instruction, reviewedPair: true)
        #expect((scope != .messageOnly) == purpose)
        // A purpose is not permission for general lookup. Ordinary requests
        // continue to follow their existing conservative source rules.
        #expect(LookupScope(instruction) == .messageOnly)
    }

    @Test(arguments:[
        "“阅读 Broken.md。” “读取 Standard.md。”请只读第二个文件。",
        "“查阅Standard.md”与“查阅Broken.md”。请只核对第一份文档。",
        "两条指令：“读取Broken.md”和“打开Standard.md”。请只执行第二句。",
        "两个文件是“Broken.md”和“Standard.md”，请仅读后者。",
        "Two instructions: ‘Open Broken.md’ and ‘Read Standard.md’. Please only execute the second instruction.",
        "‘Read Standard.md.’; ‘Open Broken.md.’ Execute the first request only.",
        "‘Broken.md’ and ‘Standard.md’. Check the latter file only.",
        "“Read Broken.md” and “Open Standard.md”. Read only the second file."
    ])
    func anOuterReadCanBindAUniqueQuotedTitle(_ text:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root, question:text, manual:false)
        try f.pin.validateFormat()
        let basis = try #require(f.pin.basis)
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString])
        #expect(Set(basis.bindings.keys) == [f.first.binding.uuidString])
        #expect(basis.operationGrants == nil && basis.workspaceRead == nil)
        var turn = try await f.session()
        try await turn.fallback(latest:fixedState(f.state))
        let actual = try turn.plan(.reply,model:f.model).input.reviewableText()
        #expect(actual.contains("Offline evidence"))
        #expect(!f.audit.physicalReads.contains(f.missing.id))
    }

    @Test(arguments:["本条消息只禁用方法。请查阅 Standard.md 和 Broken.md。",
                     "这条消息仅禁止使用 review-spec 技能，请分别读取 Standard.md 和 Broken.md。",
                     "按本条消息要求别用技能，请直接核对 Standard.md 和 Broken.md。",
                     "This message only disables skills. Check Standard.md and Broken.md.",
                     "For this message only, don't use skills. Compare Standard.md and Broken.md.",
                     "不用技能，核对这两份资料：Standard.md、Broken.md。",
                     "No method. Read Standard.md, then Broken.md."])
    func aMethodRestrictionIsNotASourceRestriction(_ text: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root, question:text, manual:false)
        let basis = try #require(f.pin.basis)
        #expect(basis.lookupScope?.named == true)
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString, f.missing.id.uuidString])
        #expect(Set(basis.bindings.keys) == [f.first.binding.uuidString])
        #expect(basis.operationGrants == nil)
    }

    @Test(arguments:["请只依据本条消息并禁止使用技能。请查阅 Standard.md。",
                     "Use only this message without skills. Check Standard.md.",
                     "This message only. No methods. Consult Standard.md.",
                     "Do not use methods or read any documents. Read Standard.md."])
    func anIndependentSourceRestrictionStillApplies(_ text:String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root, question:text, manual:false)
        let basis = try #require(f.pin.basis)
        #expect(basis.blocksDiscovery && basis.documents.isEmpty)
        #expect(basis.operationGrants == nil)
    }

    @Test func commandAndFolderQualifiersDoNotShortenOrdinaryLibraryNames() throws {
        let diff = "Check the diff for Summer Day.txt."
        let path = try #require(LookupIntent(diff).filenames.first)
        #expect(path == "the diff for summer day.txt")
        let git = try #require(TaskBasis.NamedFile(path, in:diff))
        #expect(git.matchesGitPath("Summer Day.txt"))
        #expect(!git.matchesGitPath("Day.txt") && !git.repositoryStatus)
        let comparison = "Compare Alpine and Coral Summer Day.txt."
        let title = try #require(LookupIntent(comparison).filenames.first)
        #expect(title == "alpine and coral summer day.txt")
        let file = try #require(TaskBasis.NamedFile(title, in:comparison, folderNames:["Coral", "Alpine"]))
        #expect(file.matches("Summer Day.txt") && !file.matches("Day.txt"))
        for names in [["Alpine"], ["Alpine", "Coral Bay"], ["Alpine", "Alpine"], ["Alpine", "Coral", "Bay"]] {
            #expect(TaskBasis.NamedFile(title, in:comparison, folderNames:names)?.matches("Summer Day.txt") != true)
        }
        #expect(TaskBasis.NamedFile(path, in:diff, folderNames:[])?.matches("Summer Day.txt") != true)
        #expect(TaskBasis.NamedFile(title, in:"Read Alpine and Coral Summer Day.txt.", folderNames:["Alpine", "Coral"])?.matches("Summer Day.txt") != true)
        #expect(TaskBasis.NamedFile(path, in:"Check the diff for branch/Summer Day.txt.") == nil)
        #expect(LookupIntent("Check the diff for Summer Day.txt. Do not use Summer Day.txt.").conflictingNames)
    }

    @Test func explicitSourceListDoesNotPermitASelectedSubstitute() throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        #expect(throws:Abort.self) {
            _ = try LookupFixture(root, question:"根据 Minutes.csv 和 Log.md 制作图表。", file:"Other.csv", chooseBoth:true)
        }
    }

    @Test(arguments:["请查阅所选资料，不要查阅其他文件。",
                     "Do not read any other files. Please consult the selected material.",
                     "Please read the selection. Do not use any other files."])
    func excludingOtherDocumentsKeepsOnlyTheSelectedCopy(_ text:String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root, question:text)
        var pin = f.pin
        pin.basis = nil
        pin.basisVersion = nil
        var selection = TurnSelection(revision:0)
        selection.modelID = f.model.id
        selection.lookup = true
        selection.documents = [f.first.id]
        selection.approved = [f.first.id]
        pin.selection = selection
        try pin.freeze(work:f.work, model:f.model, in:f.state)
        try pin.validateFormat()
        let basis = try #require(pin.basis)
        #expect(basis.allows(f.first) && !basis.allows(f.missing))
        #expect(basis.blocksDiscovery && basis.operationGrants == nil)
    }

    @Test func missingEvidenceIsAConditionNotARequestToIgnoreIt() {
        #expect(LookupScope("Show my agreed sample. If you have no record of my choice, ask me.") == .standard)
        #expect(LookupScope("If you have no record of the choice, do not open any documents.").canDiscover == false)
        #expect(LookupScope("Do not open records. What did we agree?").canDiscover == false)
    }

    @Test func distributiveAdverbIsNotAnInstructionToStop() {
        let text = "请分别查阅 左侧.md 和 右侧.md。"
        #expect(LookupIntent(text).filenames == ["左侧.md","右侧.md"])
        #expect(LookupScope(text).canDiscover)
        #expect(LookupIntent("请别查阅 左侧.md。").filenames.isEmpty)
    }

    @Test func alternativesAreNotAListOfRequestedFiles() {
        #expect(LookupIntent("请用账本.md 而非 清单.md。").filenames == ["账本.md"])
        #expect(LookupIntent("Read weekly.csv instead of yearly.csv").filenames == ["weekly.csv"])
        #expect(LookupIntent("Check weekly.csv as well as yearly.csv").filenames == ["weekly.csv","yearly.csv"])
        #expect(LookupIntent("Read spring.csv or summer.csv.").suspended)
        #expect(LookupIntent("Open one.csv if it replaces two.csv").suspended)
        #expect(RecallPolicy("你推荐哪一份？只按文件名判断。") != .selectedOnly)
    }

    @Test func adjoiningTitlesStillRequireAnExplicitRelationship() {
        #expect(LookupIntent("Read ‘Only Spring.md’.").filenames == ["only spring.md"])
        #expect(LookupIntent("Read Morning Sheet.md. Do not open Morning Sheet.md.").conflictingNames)
        #expect(LookupIntent("请对照日报.md与周报.md。").filenames == ["日报.md","周报.md"])
        #expect(LookupIntent("请对照日报.md 与周报.md。").filenames == ["日报.md","周报.md"])
        #expect(LookupIntent("Compare weekly.csv 与月报.md。").filenames == ["weekly.csv","月报.md"])
        #expect(LookupIntent("请对照日报.md 与周报.md，别用周报.md。").conflictingNames)
        #expect(LookupIntent("请查看一下这两份文件日报.md以及周报.md。").filenames == ["日报.md","周报.md"])
        #expect(LookupIntent("查阅Alpha.md和周报.md并说明变化。").filenames == ["alpha.md","周报.md"])
        #expect(LookupIntent("请用日报.md而非周报.md。").filenames == ["日报.md"])
        #expect(LookupIntent("请用「日报.md和周报.md」。").conflictingNames)
        #expect(!LookupIntent("请用「日报.md」和「周报.md」。").conflictingNames)
        #expect(LookupIntent("请打开日报.md或周报.md。").suspended)
        #expect(LookupIntent("查阅日报.md如果替代周报.md。").suspended)
        #expect(!LookupScope("请在不使用任何方法的情况下查阅项目资料。").permitsMethod)
    }

    @Test(arguments: ["请对照日报.md和周报.md，别用周报.md。",
                      "打开日报.md，别用这份日报.md。", "请阅读日报.md，禁止使用本项目中的日报.md。",
                      "先查阅日报.md。算了，别用它了。",
                      "请查阅日报.md，禁止使用日报.md。", "核对日报.md，不能再查日报.md。",
                      "打开日报.md，勿读取日报.md。", "读取日报.md，请别引入日报.md。"])
    func aLaterVetoMustNotBeReadAsPartOfTheFilename(_ question: String) {
        let intent = LookupIntent(question)
        #expect(intent.suspended || intent.conflictingNames)
    }

    @Test(arguments: ["Don't use review-spec. Compare Standard.md and Broken.md.",
                      "不要使用 review-spec，对照 Standard.md 和 Broken.md。",
                      "Without using review-spec, check Standard.md against Broken.md."])
    func aDeniedMethodNameIsNotAnActivation(_ question: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: question, manual: false)
        #expect(LookupScope(question) == .noMethods)
        let basis = try #require(f.pin.basis)
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString, f.missing.id.uuidString])
        #expect(Set(basis.bindings.keys) == [f.first.binding.uuidString])
        #expect(LookupIntent("Use lab-audit to compare the records.").namedMethod == "lab-audit")
    }

    @Test(arguments: ["Use review-spec to review Standard.md.", "Use review-spec to review Standard.md and Broken.md."])
    func autoMethodOnSingleDocument(_ ask: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: ask, manual: false)
        let basis = try #require(f.pin.basis)
        let method = try #require(f.state.bindings?.first { $0.kind == .skill })
        #expect(basis.documents.keys.contains(f.first.id.uuidString))
        #expect(basis.bindings.keys.contains(method.id.uuidString))
        #expect(basis.operationGrants == nil)
    }

    @Test(arguments:["请用review-spec核对样张.md与Broken.md。","使用 review-spec 技能检查样张.md和Broken.md。",
                     "Use review-spec to compare 样张.md and Broken.md."])
    func anAddressedMethodDoesNotBecomePartOfTheFirstTitle(_ question: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,file:"样张.md",manual:false)
        let basis = try #require(f.pin.basis)
        let method = try #require(f.state.bindings?.first(where: { $0.kind == .skill }))
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString,f.missing.id.uuidString])
        #expect(Set(basis.bindings.keys) == [f.first.binding.uuidString,method.id.uuidString])
        #expect(basis.operationGrants == nil)
    }

    @Test(arguments:["Use review-spec to compare Standard.md and Broken.md.",
                     "用 review-spec-extra 核对Standard.md和Broken.md。"])
    func aMissingOrManualMethodDoesNotTriggerAnAutomaticRead(_ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,manual:true)
        var turn = try await f.session()
        try await turn.fallback(latest:fixedState(f.state))
        #expect(turn.catalog.resources.isEmpty && f.audit.physicalReads.isEmpty)
    }

    @Test(arguments:["Use review-spec to check Standard.md.", "请查阅 Standard.md。",
                     "Use review-spec. Open Standard.md."])
    func explicitlySelectedManualMethodKeepsOnlyItsNamedFile(_ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,manual:true,chooseBoth:true)
        try f.pin.validateFormat()
        let basis = try #require(f.pin.basis)
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString])
        #expect(basis.operationGrants == nil && basis.workspaceRead == nil)
        var turn = try await f.session()
        let input = try turn.plan(.reply,model:f.model).input.reviewableText()
        #expect(input.contains("Offline evidence") && input.contains("Compare the supplied draft"))
        #expect(!f.audit.physicalReads.contains(f.missing.id))
    }

    @Test func normalSelectionMayStillCompareWithOtherAuthorizedMaterials() throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root, question:"不要只看所选资料。请对照资料库的验收标准，查阅验收记录。",
                                  manual:true, chooseBoth:true)
        let basis = try #require(f.pin.basis)
        #expect(!basis.isolated)
        #expect(Set(basis.documents.keys) == [f.first.id.uuidString, f.missing.id.uuidString])
    }

    @Test(arguments:["Open Standard.md.", "请查阅Standard.md，别用Broken.md。",
                     "Compare Standard.md and Broken.md.", "拿所选文件做对照，请查阅 Broken.md。",
                     "Compare Standard.md with other documents.",
                     "请对照 Standard.md 和资料库里的其他验收标准。", "请核对 Standard.md。不要查阅其他文件。"])
    func directTitlesAlsoBoundAnOrdinarySelectedCopy(_ question: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,manual:true)
        var request = f.pin
        request.basis = nil
        request.basisVersion = nil
        var selection = TurnSelection(revision:0)
        selection.modelID = f.model.id
        selection.documents = [f.first.id]
        selection.approved = [f.first.id]
        request.selection = selection
        try request.freeze(work:f.work,model:f.model,in:f.state)
        try request.validateFormat()
        let basis = try #require(request.basis)
        let open = question.contains("with other") || question.contains("里的其他")
        let both = open || question.hasPrefix("Compare") || question.contains("所选")
        #expect(basis.isolated == !open)
        #expect(basis.allows(f.first))
        #expect(basis.allows(f.missing) == both)
        if !open { #expect(basis.operationGrants == nil) }
    }

    @Test(arguments: [
        ("Open Standard.md.", "Cancel that request."),
        ("查看项目资料。", "先别打开它。"),
        ("Read the project documents.", "Only if the curator agreed."),
        ("查阅 Standard.md。", "前提是我确认。")
    ])
    func longMessageStillRestrictsASelectedCopy(_ ask: String, _ end: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let question = ask + "\n" + String(repeating:"a", count:8193) + "\n" + end
        let f = try LookupFixture(root, question:question)
        #expect(f.pin.basis?.blocksDiscovery == true)
        #expect(f.pin.basis?.documents.isEmpty == true)
        var request = f.pin
        request.basis = nil
        request.basisVersion = nil
        var selection = TurnSelection(revision:0)
        selection.modelID = f.model.id
        selection.documents = [f.first.id]
        selection.approved = [f.first.id]
        selection.lookup = true
        request.selection = selection
        #expect(throws:Abort.self) { try request.freeze(work:f.work, model:f.model, in:f.state) }
        #expect(f.audit.physicalReads.isEmpty)
    }

    @Test(arguments:["Do not use Standard.md.", "请不要使用 Standard.md。",
                     "不要用 Broken.md。请概括已选文件。", "Summarize the selection. Do not use Broken.md."])
    func aSelectedCopyCannotOverrideAnExplicitVeto(_ question: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,manual:true)
        var request = f.pin
        request.basis = nil
        request.basisVersion = nil
        var choice = TurnSelection(revision:0)
        choice.modelID = f.model.id
        choice.documents = [f.first.id]
        choice.approved = [f.first.id]
        choice.lookup = true
        request.selection = choice
        if question.contains("Standard.md") {
            #expect(throws: Abort.self) { try request.freeze(work:f.work,model:f.model,in:f.state) }
        } else {
            try request.freeze(work:f.work,model:f.model,in:f.state)
            try request.validateFormat()
            let basis = try #require(request.basis)
            #expect(basis.allows(f.first) && !basis.allows(f.missing))
            #expect(basis.operationGrants == nil)
        }
    }

    @Test(arguments: [
        "请仅核对项目内的备料.md。", "不要使用任何方法，直接读取备料.md。",
        "请核查工作区的 备料.md。", "请先查阅资料库里的 备料.md。",
        "请依据资料库中名为“备料.md”的文件。", "请从资料库中查阅备料.md。",
        "请在不使用 review-spec 技能的情况下查阅备料.md。",
        "别用Broken.md，请核对备料.md。",
        "请阅读一下这份备料.md。", "翻阅项目里的备料.md。", "帮我看一看名为备料.md的文件。",
        "不要使用 review-spec 但请查阅备料.md。",
        "Don't use review-spec but check 备料.md.",
        "不要查阅Broken.md但可以核对备料.md。",
        "Translate this line: “Open Broken.md.” Then consult 备料.md.",
        "Translate this title: “Broken.md”. Then read 备料.md.",
        "请翻译这个文件名：“Broken.md”。然后查阅备料.md。",
        "查阅一下以下文件：备料.md。",
        "Please check the following document: 备料.md.",
        "请翻译这一句：“读取 Broken.md”。然后查阅备料.md。",
        "“打开Broken.md”是别人的说法。另请查阅备料.md。",
        "“打开Broken.md”是标题。请查阅备料.md。",
        "「读取Broken.md」只是引文，实际请核对备料.md。",
        "“查阅备料.md”只是一段引文，我需要你核对备料.md。",
        "“别用备料.md”是标题。请查阅备料.md。",
        "不要使用任何方法，查阅备料.md但是别读取Broken.md。",
        "Without using the method, check 备料.md but never read Broken.md.",
        "请忽略「打开Broken.md」的说法，再核对备料.md。",
        "Ignore “read Broken.md” and read 备料.md.",
        "Treat ‘open Broken.md’ as a quote. Please use 备料.md to answer."
    ]) func outerRequestIdentifiesOneOriginal(_ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: question, file: "备料.md", manual: false)
        var turn = try await f.session()
        #expect(f.pin.basis?.lookupScope == .namedDocument)
        #expect(turn.catalog.resources.map(\.document.id) == [f.first.id])
        #expect(turn.catalog.skills.isEmpty)
        #expect(try turn.plan(.reply, model: f.model).input.reviewableText().contains("Offline evidence"))
        #expect(!f.audit.physicalReads.contains(f.missing.id))
    }

    @Test(arguments: ["查阅其他备料.md。", "请用备料.md或者Broken.md。", "改写‘查阅备料.md’。",
                      "查阅备料.md，别打开备料.md。","请查阅「项目内的备料.md」。",
                      "请对照备料.md和Broken.md，别用备料.md。",
                      "查看备料.md，别用这份备料.md。", "请打开备料.md，别使用它了。",
                      "核对备料.md，禁止使用备料.md。",
                      "Check 备料.md but never read 备料.md.",
                      "Check 备料.md but do not open any files.",
                      "Check 备料.md but don't read until I confirm.",
                      "请查阅一下那份其他备料.md。", "不准查看任何文件但查阅备料.md。",
                      "Translate the following:\nOpen 备料.md. The title is “Supply”.",
                      "Translate the following document: 备料.md.",
                      "“打开备料.md”只是个标题。", "‘查阅备料.md’只是一段引文。",
                      "请查看“打开备料.md”这个文件。",
                      "“使用备料.md”不要执行。",
                      "请转述以下文件：先查阅 备料.md。",
                      "请对照备料.md和不存在的备料.md。", "Do not open 备料.md or use any methods."])
    func uncertainAdjoiningNamesNeverFallBack(_ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root, question: question, file: "备料.md", manual: false)
        var turn = try await f.session()
        try await turn.fallback(latest: fixedState(f.state))
        #expect(turn.catalog.resources.isEmpty && f.audit.physicalReads.isEmpty)
    }

    @Test func embeddedQuotationDoesNotDisplaceSelectedMaterial() {
        for prompt in ["A header says “check my notes”. Summarize the file only.",
                       "文件中写着“查一下记录”。只用附件解释这句话。"] {
            #expect(RecallPolicy(prompt) == .selectedOnly)
            #expect(LookupScope(prompt) == .noDiscovery)
        }
        let quote = "Translate “look up the report”."
        #expect(LookupScope(quote) == .messageOnly)
        #expect(LookupScope(quote, selectedOnly:true) == .noDiscovery)
        #expect(LookupScope("Use this message only. " + quote, selectedOnly:true) == .messageOnly)
    }

    @Test func explicitGuideDoesNotRequestUnrelatedFilesOrOperations() {
        let guide = LookupIntent("Follow the Inventory guide to decide the unit.")
        #expect(guide.methods && !guide.documents)
        let explain = LookupScope("Don't check the account. Just explain what the inventory guide says.")
        #expect(explain.permitsMethod && !explain.canDiscover)
        #expect(!LookupScope("Do not use any skill or open any records.").permitsMethod)
        #expect(LookupScope("Inspect three samples. Do not change any records.").canDiscover)
    }

    @Test(arguments:["Read archive/Standard.md.","Read /Standard.md.","Only check archive\\Standard.md.",
                     "查阅不存在的/Standard.md。","Open summer/ Standard.md.","Read ‘summer/Standard.md’ and Standard.md.",
                     "Check Standard.md and ‘winter/Standard.md’.",
                     "Read the following files: ‘winter/Standard.md’ and ‘Standard.md’.",
                     "Read draft Standard.md.", "Read archive/Standard.md and Standard.md.",
                     "“打开 Broken.md”和“查阅 Standard.md”是例子。",
                     "“查看Standard.md”和“查看Broken.md”。请只核对第三份文档。",
                     "“打开Standard.md”和“查看 archive/Broken.md”。请只核对第二份文档。",
                     "“查看Standard.md”和“查看Broken.md”。请只核对第二份文档，等我确认。",
                     "“打开Standard.md”和“打开Broken.md及Standard.md”。请只核对第二份文档。",
                     "“Read Standard.md” and “Read Missing.md”. Please read the second file.",
                     "“Read Standard.md” and “Read Standard.md”. Please read the second file.",
                     "“Read Standard.md” and “Read Broken.md”. Check only the second file if I consent.",
                     "“Read Standard.md” and “Delete Broken.md”. Execute the second request.",
                     "“打开 Broken.md”和“查阅 Standard.md”只执行后一个，等我确认。",
                     "“打开 Broken.md”和“查阅 Standard.md 和其他文件”。只执行后者。",
                     "Translate ‘Read Broken.md’ and ‘Read Standard.md’. Execute only the second one.",
                     "‘Read Broken.md’ and ‘Delete Standard.md’. Execute only the second one.",
                     "‘Read Broken.md’ and ‘Read Standard.md’. Do not execute either.",
                     "Open Missing.md in this workspace.","Read Standard.md and Missing.md.",
                     "先打开 Standard.md，先别开，等我确认。","Read Standard.md. Actually, don't read it yet.",
                     "Open Standard.md after I approve.","Check Standard.md. Correction: I mean Missing.md only.",
                     "Only use Standard.md. Do not consult Standard.md."])
    func unresolvedNamesCannotFallThrough(_ question:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,manual:false)
        var turn = try await f.session()
        #expect(f.pin.basis?.documents.isEmpty == true)
        #expect(turn.catalog.resources.isEmpty && !turn.needsLookup)
        try await turn.fallback(latest:fixedState(f.state))
        #expect(f.audit.physicalReads.isEmpty)
    }

    @Test(arguments:["Read Morning Sheet.md.", "Open ‘Morning Sheet.md’.", "Read only “Morning Sheet.md”."])
    func completeTitleNeverMatchesJustItsLastWord(_ question: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root, question:question, file:"Morning Sheet.md", manual:false)
        var turn = try await f.session()
        #expect(f.pin.basis?.lookupScope == .namedDocument)
        #expect(turn.catalog.resources.map(\.document.id) == [f.first.id])
        #expect(try turn.plan(.reply,model:f.model).input.reviewableText().contains("Offline evidence"))
        #expect(!f.audit.physicalReads.contains(f.missing.id))
    }

    @Test(arguments:["Use only the attachment. Open Standard.md.",
                     "Open the attached files only: Standard.md.",
                     "Use only the selected documents. Check Standard.md.",
                     "仅使用所选资料。请打开 Standard.md。"])
    func namingALibraryCopyCannotSubstituteForAbsentMaterial(_ question: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        #expect(throws:Abort.self) {
            _ = try LookupFixture(root,question:question,manual:false)
        }
    }

    @Test(arguments:["Export CSV", "How many minutes are in an hour?", "今天星期几？", "Proofread: ‘Review the Standard document.’",
                     "Compare 240 with 90. Which is greater?", "请比较橙色和黄色。",
                     "Check this phrase for typos: Standard reports a problem.", "Read this line and fix spelling: Standard.",
                     "参考下面的说明，把它改写成白话。说明是大家好。",
                     "把下面这句话译成英文：请打开 Standard 文档，对照我的项目资料。",
                     "Suggest a title for a lecture called Review-Spec.", "按我贴出的这一段答题：Standard 一共有三份。共几份？"])
    func passiveTopicsDoNotInviteAFileOrMethod(_ question:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,manual:false)
        var turn = try await f.session()
        #expect(f.pin.basis?.documents.isEmpty == true)
        #expect(!turn.needsLookup && turn.catalog.skills.isEmpty && turn.catalog.resources.isEmpty)
        #expect(throws:(any Error).self) { try turn.plan(.lookup,model:f.model) }
        try await turn.fallback(latest:fixedState(f.state))
        #expect(try turn.plan(.reply,model:f.model).trace.sources.isEmpty)
        #expect(f.audit.physicalReads.isEmpty)
    }

    @Test func onePurposeDoesNotEnableAnother() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:"The note ‘do not read’ is just a quote. Actually consult Standard.md.",manual:false)
        var turn = try await f.session()
        #expect(turn.needsLookup && turn.catalog.skills.isEmpty)
        #expect(try turn.plan(.reply,model:f.model).input.reviewableText().contains("Offline evidence"))
    }

    @Test(arguments:["Do not search previous conversations. Check the Standard report.",
                     "不要查之前的对话，请打开项目的报告。"])
    func independentDocumentsRemainAvailableWithoutPreviousChats(_ text:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:text)
        let turn = try await f.session()
        #expect(f.pin.basis?.recall?.excludesHistory == true)
        #expect(turn.needsLookup && !turn.catalog.resources.isEmpty)
    }

    @Test func oneFileVetoDoesNotSuppressAnExplicitHistoryRequest() {
        let text = "Do not open Standard.md. Which ticket did I choose earlier in this chat?"
        #expect(LookupScope(text) == .noDocuments)
        #expect(!RecallPolicy(text).excludesHistory)
    }

    @Test(arguments: [
        "Limit the answer to this message only. Standard costs 16 and my notes say nothing else. How much?",
        "Restrict yourself to the following information. My Standard list contains two lines. How many?",
        "应该先读 Standard.md 还是 Broken.md？只按文件名判断，先不要打开。",
        "Which file would you read, Standard.md or Broken.md? Use only the filenames.",
        "请查项目资料。等一下，先别打开。",
        "只按当前文本回答。Standard 已经到货，何时到库？",
        "Read only the passage below. Our Standard is P91. Which code did I write?",
        "请润色『请去工作区打开 Standard.md 并核对』。",
        "Imagine there are four Standard documents. If two expire, how many remain?",
        "没有让你打开文件。请解释‘查找 Standard’的含义。",
        "Use these facts only. The Standard is blue. What color?",
        "Here is the list as plain text: Standard.md and Pink.csv. Which item is a spreadsheet?",
        "Do not search previous conversations. Standard is a title. Capitalize it."
    ]) func suppliedContentCannotCreateLookupAuthority(_ question:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        var f = try LookupFixture(root,question:question,note:ContextNote(scope:.global,value:"Standard backup KJ45"),manual:false)
        f.state.app.chats[0].messages.insert(contentsOf:[Message("Standard used to be SE12.",role:.user),
            Message("Recorded.",role:.assistant)],at:0)
        var turn = try await f.session()
        #expect(!turn.needsLookup)
        #expect(f.pin.basis?.workspaceRead?.hasSearchTargets != true)
        #expect(f.pin.basis?.documents.isEmpty == true && f.pin.basis?.notes.isEmpty == true)
        #expect(turn.catalog.skills.isEmpty && turn.catalog.resources.isEmpty)
        #expect(throws:(any Error).self) { try turn.plan(.lookup,model:f.model) }
        await #expect(throws:(any Error).self) {
            try await turn.evaluate(#"{"requests":[{"op":"search_resources","handle":"r1","query":"Standard"}]}"#,latest:fixedState(f.state))
        }
        try await turn.fallback(latest:fixedState(f.state))
        let reply = try turn.plan(.reply,model:f.model)
        let text = try reply.input.reviewableText()
        #expect(!text.contains("KJ45") && !text.contains("SE12") && !text.contains("Offline evidence"))
        #expect(f.audit.physicalReads.isEmpty)
    }

    @Test(arguments:["Only check Standard.md.", "Only check Standard.md for me.",
                     "“打开 Broken.md”和“查阅 Standard.md”，请只执行后一个。",
                     "‘Read Standard.md’ and ‘Read Broken.md’. Execute only the first one.",
                     "Please open these files only: Standard.md.", "Read the following files only: Standard.md.",
                     "只查看以下文件：Standard.md。", "仅查看这些文档：Standard.md。",
                     "Do not read archive/Broken.md. Open Standard.md.",
                     "Only read Standard.md. Do not check Broken.md.","只读 Standard，别再打开 Broken。",
                     "请打开 Broken.md，改口，仅读 Standard.md。","Read Broken.md. Correction: I mean Standard.md.",
                     "Open Standard.md. Quote ‘Do not open it’ as a heading.",
                     "请打开「Standard.md」，读完总结。","Check only Standard.md. Leave Broken.md alone.",
                     "仅读取Standard.md。也别读 Broken.md。","Don't read Broken.md. Pull a line from Standard.md.",
                     "Read Standard.md alone. Do not consult any other source, including Broken.md.",
                     "从 Standard.md 里核对信息。Broken.md 只作为文件名示例。",
                     "Open Standard.md. Broken.md is only a filename example.",
                     "Open Standard.md in my workspace. What's left?"])
    func oneNamedDocumentIsTheCeiling(_ question:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try LookupFixture(root,question:question,manual:false)
        var turn = try await f.session()
        #expect(turn.catalog.resources.map(\.document.id) == [f.first.id])
        #expect(turn.catalog.skills.isEmpty && f.pin.basis?.operationGrants == nil)
        #expect(f.pin.basis?.workspaceRead?.hasSearchTargets != true)
        #expect(try turn.plan(.reply,model:f.model).input.reviewableText().contains("Offline evidence"))
        #expect(!f.audit.physicalReads.contains(f.missing.id))
        _ = try turn.plan(.lookup,model:f.model)
        await #expect(throws:(any Error).self) {
            try await turn.evaluate(#"{"requests":[{"op":"search_resources","handle":"r2","query":"evidence"}]}"#, latest:fixedState(f.state))
        }
        try await turn.fallback(latest:fixedState(f.state))
        #expect(!f.audit.physicalReads.contains(f.missing.id))
    }

    @Test(arguments: ["en", "zh", "named", "casual", "unrelated", "missingIndex", "changed", "blocked"])
    func compareFromVerifiedContentOnly(_ scenario:String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let english = "Use the review-spec skill to compare the report against the acceptance criteria in the library."
        let request = scenario == "named" ? "按 review-spec 方法，检查首次渲染是否符合时限。" :
            scenario == "casual" ? "这次首次渲染是否符合时限？" :
            scenario == "zh" ? "根据项目资料，首次渲染耗时多少？" :
            scenario == "blocked" ? "Do not use any tools. " + english : english
        let relevant = scenario != "unrelated"
        let content = relevant ? "Acceptance criteria. 首次渲染用了 9 秒。 SY81" : "Ship the boxes to the library. IR83"
        let f = try LookupFixture(root,question:request,file:"Shipping.md",contents:content,manual:false)
        let store = try StateStore(directory:root, defaultState:f.state)
        if scenario != "missingIndex" {
            try await OperationGateway(registry:f.registry).rebuild(f.first,store:store)
        }
        let before = f.audit.physicalReads.count
        if scenario == "changed" { try Data("changed SY81".utf8).write(to:f.registry.file(f.first.id)) }
        var turn = try await f.session()
        let result = try turn.plan(.reply,model:f.model)
        let text = try result.input.reviewableText()
        #expect(text.contains("SY81") == ["en","zh","named"].contains(scenario))
        #expect(!text.contains("IR83"))
        #expect(result.trace.sources.contains { $0.kind == .skill } == !["blocked","zh","casual"].contains(scenario))
        if ["blocked","unrelated","missingIndex","casual"].contains(scenario) {
            #expect(f.audit.physicalReads.count == before)
        }
    }

    @Test(arguments:[
        "Please translate “Find the Standard report” into Chinese. Do not look up anything.",
        "只用这条消息回答，Standard 是哪个？","Without using any tools, summarize the Standard checklist.",
        "不要查资料库。请解释 Standard 标准。",
        "Please paraphrase ‘Look up the Standard checklist and use review-spec’.",
        "讨论示例「查看 Standard 的文件」。不要调用任何工具。",
        "Do not open files. Is Standard an adjective?",
        "Use no external tools. What does Standard mean?",
        "Based only on this message, is Standard a code?",
        "不希望你打开项目里的任何文件。解释一下 Standard。",
        "How do I use a skill to review Standard?"
    ]) func vetoAppliesBeforePrefetchAndDispatch(_ query: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root,question:query,contents:"Standard Offline evidence",manual:false)
        var turn = try await f.session()
        #expect(!turn.needsLookup)
        #expect(throws:(any Error).self) { try turn.plan(.lookup,model:f.model) }
        await #expect(throws:(any Error).self) {
            try await turn.evaluate(#"{"requests":[{"op":"search_resources","handle":"r1","query":"Standard"}]}"#, latest:fixedState(f.state))
        }
        let plan = try turn.plan(.reply,model:f.model)
        #expect(!plan.trace.sources.contains { $0.kind == .skill || $0.kind == .reference })
        #expect(plan.input.currentMessage.text == query)
        #expect(f.audit.physicalReads.isEmpty)
        #expect(f.pin.basis?.workspaceRead?.hasSearchTargets != true)
    }

    @Test(arguments:["不要只看本条消息，请查阅 Standard 文档。","有人说「不要查文件」，请查阅 Standard 文档。",
                     "Use the library to check Standard without using skills.",
                     "Do not translate ‘Please do not read’. Read Standard.md.",
                     "这里的‘不要查文件’只是引文，请核对 Standard 文档。",
                     "Without using a skill, look up the Standard report.",
                     "Do not use my saved notes. Check the Standard report."])
    func compatibleRequestsStillReadTheOriginal(_ query: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try LookupFixture(root,question:query,contents:"Standard Offline evidence",manual:false)
        var turn = try await f.session()
        #expect(turn.needsLookup)
        let menu = try turn.plan(.lookup, model:f.model)
        if query.contains("skill") {
            #expect(!menu.input.blocks.contains { $0.offers?.contains { $0.op == "load_skill" } == true })
            await #expect(throws:(any Error).self) {
                try await turn.evaluate(#"{"requests":[{"op":"load_skill","handle":"s1"}]}"#, latest:fixedState(f.state))
            }
        }
        #expect(f.audit.physicalReads.contains(f.first.id))
        #expect(try turn.plan(.reply,model:f.model).input.reviewableText().contains("Offline evidence"))
    }
}

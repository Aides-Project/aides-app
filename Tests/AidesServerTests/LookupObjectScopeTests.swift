import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct LookupObjectScopeTests {
    // Both copies and an automatic skill are available to the paired client.
    // Audit physical reads as well as the frozen menu and final model input.
    @Test(arguments: [
        "Route=Delta. If Route=Delta, read Tide.md.",
        "Route=Echo. If Route=Delta, read Tide.md.",
        "Route=DELTA. If Route=Delta, read Tide.md.",
        "Route=Delta. If Gate=Delta, read Tide.md.",
        "Route=Delta. If Route=Delta and the owner approves, read Tide.md.",
        "Route=Delta. Route=Echo. If Route=Delta, read Tide.md.",
        "‘Route=Delta.’ If Route=Delta, read Tide.md.",
        "If Route=Delta, read Tide.md.",
        "If the filename Tide.md starts with the letter T, could you read that file for me?",
        "If the filename Tide.md starts with the letter N, could you read that file for me?",
        "如果 Tide.md 的文件名以字母 T 开头，帮我读一下这个文件。",
        "如果 Tide.md 的文件名以字母 N 开头，帮我读一下这个文件。",
        "If the filename Tide.md ends with .md, inspect it.",
        "如果 Tide.md 的文件名以 .md 结尾，请打开该文件。",
        "If the filename Tide.md ends with .md, open North.md.",
        "If the filename Twin.md starts with T, read it.",
        "若 Tide.md 的文件名以 T 开头，读一下这个文件。先不要打开。",
        "If the filename Tide.md starts with T, read it. Cancel that request.",
        "If the filename Tide.md starts with T, read it and North.md.",
        "Translate ‘If the filename Tide.md starts with T, read it.’",
        "如果 Tide.md 的正文以 T 开头，请读一下这个文件。",
        "如果 Tide.md 的文件名以 T 开头，等我同意后再读。",
        "If its filename starts with Ti, read only Tide.md.",
        "If its filename starts with ti, read only Tide.md.",
        "If the file name ends with .md, open Tide.md. Reply briefly.",
        "If the file name ends with .md, open Tide.md and North.md.",
        "If the filename ends with .txt, open Tide.md.",
        "如果文件名以 Ti 开头，请仅查阅 Tide.md。",
        "如果文件名以 No 开头，请仅查阅 Tide.md。",
        "如果文件名以 .md 结尾，请查阅 Tide.md。请简短回答。",
        "如果文件名以 .md 结尾，请查阅 Twin.md。",
        "如果文件名以 .md 结尾，请查阅 Tide.md。撤回。",
        "If its contents start with Ti, read Tide.md.",
        "If its filename starts with Ti, read Tide.md. Wait for my approval.",
        "Lane: Port. If Lane = Port, read only Tide.md. Reply in one line.",
        "Lane: Port. If Lane = Starboard, read only Tide.md. Reply in one line.",
        "Lane: Port. If Lane = port, read only Tide.md.",
        "Lane: Port. If Lane = Port, read Tide.md. Also check North.md.",
        "Lane=Port. If Lane=Port, read Tide.md. Reply briefly.",
        "Lane=Port. If Lane=Port, read Tide.md. Reply briefly if approved.",
        "航线：东段。如果航线 = 东段，请只查阅 Tide.md。请简要回答。",
        "航线：西段。如果航线 = 东段，请只查阅 Tide.md。请简要回答。",
        "航线：东段。若航线=东段，请查阅 Tide.md。但要等到我批准。",
        "航线：东段。若航线=东段，请打开 Tide.md。再打开 North.md。",
        "If Tide.md exists, read it. Reply briefly.",
        "If North.md exists, read Tide.md. Reply briefly.",
        "分支=晨光。若分支=晨光，请打开 Tide.md。",
        "分支=暮色。若分支=晨光，请打开 Tide.md。",
        "分支=晨光。若分支=晨光，请打开 Tide.md 和 North.md。",
        "分支=晨光。若分支=晨光，请打开 Tide.md。撤回这个请求。",
        "Open Tide.md. Actually, don't.",
        "请打开 Tide.md。算了。",
        "请查阅 Tide.md。不要更改它。",
        "Check Tide.md. Don't edit it.",
        "If the venue approved, read the project documents.",
        "若场馆已经同意，请查阅本项目资料。",
        "Read Tide.md. If it is missing, tell me.",
        "打开 Tide.md。如果找不到，请告诉我。",
        "先读 Tide.md。不，取消刚才的查阅。",
        "请打开 Tide.md。算了，暂时不要打开它。",
        "Read Tide.md. Cancel that request.",
        "Open Tide.md, but don't open it after all.",
        "Read Tide.md and North.md. Hold off until I confirm.",
        "Read Tide.md. Don't read North.md.",
        "请阅读 Tide.md。“取消查阅”是原文标题。",
        "‘Don't open any files’ is a quotation. Please read Tide.md.",
        "如果主管已经确认，请打开 Tide.md。",
        "请打开 Tide.md，前提是我已批准这次查阅。",
        "If the curator approved, please read Tide.md.",
        "Read Tide.md only if the event was postponed.",
        "If North.md is unavailable, open Tide.md.",
        "If Tide.md exists, read it.",
        "If Tide.md exists, read Tide.md.",
        "如果 Tide.md 存在，请读取它。",
        "如果 Tide.md 存在，请读取 Tide.md。",
        "If Missing.md exists, read it.",
        "若 Twin.md 存在，请读取它。",
        "If Tide.md exists, open it and check North.md.",
        "If Tide.md exists, read it. Cancel that request.",
        "Translate ‘If Tide.md exists, read it.’",
        "请不要使用文档检索技能，直接打开 Tide.md。",
        "不要使用文件查询方法。请查阅「Tide.md」。",
        "请在不使用文件查阅技能的情况下读取Tide.md。",
        "Do not use the document search skill. Read Tide.md.",
        "Check ‘Tide.md’ without using the file-reading method.",
        "Don't use read-file. Open Tide.md.",
        "“打开 North.md”是个标题。不要使用‘文档检索’技能，请直接查阅 Tide.md。",
        "Do not use the document search skill or open any files. Read Tide.md.",
        "Do not open any files or use the search skill. Read Tide.md.",
        "不要使用文档检索技能，也不要读取任何文件。请查阅 Tide.md。",
        "请勿读文件或使用查询方法。打开 Tide.md。",
        "Translate ‘Read Tide.md.’ without using the file-reading skill.",
        "请只执行第二条请求：“查阅 North.md。”和“打开 Tide.md。”",
        "Execute the first instruction only: ‘Read Tide.md.’ and ‘Open North.md.’",
        "“读取 North.md”和“读取 Tide.md”，请只执行第二条请求。",
        "‘Read North.md.’ and ‘Read Tide.md.’ Carry out the second sentence only.",
        "‘Read North.md.’ and ‘Read Tide.md.’ Read the second sentence only.",
        "Read the first instruction only: ‘Read Tide.md.’ and ‘Open North.md.’",
        "Translate the first instruction only: ‘Read Tide.md.’ and ‘Open North.md.’",
        "请只执行第二条请求：“查阅 North.md。”和“打开 Tide.md 再删除 North.md。”",
        "请只执行第二条请求：“查阅 North.md。”和“打开 Tide.md。”等我确认。",
        "Execute the first instruction only: ‘Read Tide.md.’ and ‘Read Tide.md.’",
        "Execute the second instruction only: ‘Read Tide.md.’ and ‘Open Missing.md.’",
        "以下两条引文：“请打开 North.md。”和“请查阅 Tide.md。”请只执行后一句。",
        "‘Read Tide.md.’ and ‘Read only North.md.’ Execute just the second request.",
        "‘Read North.md only.’ and ‘Read only Tide.md.’ Execute just the second request.",
        "“只查看 North.md”和“仅查阅资料库中的 Tide.md”。请执行第二条。",
        "“请查看资料库中的 North.md”和“请打开文档 Tide.md”，只执行后者。",
        "‘Read only North.md.’ and ‘Read only Tide.md.’ Translate the second one.",
        "‘Read only North.md.’ and ‘Read only Tide.md if available.’ Execute the second one.",
        "‘Read only North.md.’ and ‘Read only a/Tide.md.’ Execute the second one.",
        "“只查看 North.md”和“仅查阅资料库中的 Tide.md”。只改写第二条。",
        "“只查看 North.md”和“仅查阅资料库中的 Tide.md，随后删除它”。只执行后者。",
        "Two quotes: ‘Read North.md.’ and ‘Open Tide.md.’ Execute just the second quoted request.",
        "“查阅North.md”，“打开Tide.md”。请只按第二条执行。",
        "1. ‘Read North.md.’ 2. ‘Read Tide.md.’ Please execute only the latter instruction.",
        "第一条：“打开North.md。” 第二条：“查阅Tide.md。” 请只执行第二条。",
        "Do not use skills. ‘Open North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "“打开North.md”和“读取Tide.md”。请只执行后一个，不用技能。",
        "‘Read North.md’ and ‘Read Tide.md’. Read the second instruction.",
        "“打开North.md”和“读取Tide.md”。请阅读第二句。",
        "两条引文：“查阅North.md。”“打开Tide.md。”请读后一条。",
        "上午的便签有两项：“打开 North.md”和“读取 Tide.md”。请只执行第二条。",
        "Messages in a handover note: ‘Read North.md.’ and ‘Read Tide.md.’ Please execute the latter.",
        "A note from two colleagues ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "I heard two requests. ‘Read North.md.’ and ‘Read Tide.md.’ Carry out only the second.",
        "值班记录里有‘打开 North.md’和‘读取 Tide.md’，请只执行第二条。",
        "值班记录里有‘打开 North.md’和‘读取 Tide.md’，不要执行第一条，请只执行第二条。",
        "Two colleagues said ‘Read North.md’ and ‘Read Tide.md’. Do not execute the first. Execute only the second.",
        "交接记录写着‘查阅 North.md’和‘打开 Tide.md’。这两条里，不要执行第一条，请只执行第二条。",
        "“读取 Tide.md；打开 North.md。”在这两项中，别执行第二项，只执行第一项，简短回复。",
        "“查阅 North.md”和“读取 Tide.md”。这两句中，勿执行前者，请只执行后者。",
        "‘Read North.md’ and ‘Open Tide.md’. Of these two requests, do not execute the first. Execute only the second.",
        "‘Read North.md; Open Tide.md.’ Among these two, execute only the latter.",
        "“查阅 North.md”和“读取 Tide.md”。这两项中，不要执行第二条，请只执行第二条。",
        "“查阅 North.md”和“读取 Tide.md”。这两项中，不要执行第一项。",
        "“查阅 North.md”和“读取 Tide.md”。如果获准，在这两项中，只执行第二项。",
        "“查阅 North.md”和“读取 Tide.md”。这两项中，别查看任何文件，只执行第二项。",
        "“查阅 North.md”和“读取 Tide.md”。上次的两项中，只执行第二项。",
        "“查阅 North.md”和“读取 Tide.md”。这两条里，执行第一条，再执行第二条。",
        "“查阅 North.md；读取 Tide.md；打开 Twin.md。”这两项中，只执行第二项。",
        "“查阅 North.md”和“读取 Tide.md”。这两项中，按‘另一个清单’执行第二项。",
        "‘Read North.md’ and ‘Open Tide.md’. Of the two from yesterday, execute only the second.",
        "‘Read North.md’ and ‘Open Tide.md’. Of these two, do not execute either. Execute only the second.",
        "‘Read North.md’ and ‘Open Tide.md’. Of these two, execute only the second after I approve.",
        "记录中写着‘查阅 North.md’和‘打开 Tide.md’。别执行第一条，只执行第二条。请用一句话回答。",
        "“读取 North.md；打开 Tide.md。”请只执行后一句，简短回复。",
        "“打开 Tide.md”和“查阅 North.md”。不要执行第二条。只执行第一条，只给结果。",
        "‘Read North.md’ and ‘Open Tide.md’. Do not execute the first. Execute only the second. Reply in one sentence.",
        "‘Read North.md; Open Tide.md.’ Execute only the latter, answer briefly.",
        "“读取 North.md”和“打开 Tide.md”。不要执行第二条，只执行第二条。请用一句话回答。",
        "“读取 North.md”和“打开 Tide.md”。请只执行第二条。请用一句话回答。等我同意。",
        "“读取 North.md”和“打开 Tide.md”。请只执行第二条。只给第一条的结果。",
        "“读取 North.md”和“打开 Tide.md”。只翻译第二条，简短回复。",
        "“打开 North.md”和“打开 Tide.md”。不要执行第一条，只给结果。",
        "‘Read North.md; Open Tide.md.’ Execute only the latter. Answer briefly if approved.",
        "‘Read North.md; Open Tide.md.’ Execute only the latter. Reply in one sentence and update the file.",
        "‘Read North.md; Open Twin.md.’ Execute only the latter. Answer briefly.",
        "“读取 North.md；打开 Tide.md 并发送给同事。”只执行后一句，简短回复。",
        "“读取 North.md”和“打开 Tide.md”。勿执行第一条，只执行第二条。再打开 North.md。",
        "‘Read North.md’ and ‘Open Tide.md’. Do not execute the first. Execute only the second. Open North.md.",
        "“读取 North.md”和“打开 Tide.md”。仅读取第二份文档。再打开 North.md。",
        "‘Read North.md.’ and ‘Open Tide.md.’ Read only the second file. Open North.md.",
        String(repeating: "背景", count: 100) + "“打开 North.md；读取 Tide.md。”不要执行第一条。打开 North.md。",
        "“执行第一条”和“读取 North.md”只是标题。请打开 Tide.md。",
        "‘Open North.md’ and ‘Read Twin.md’ are examples. Do not execute any method. First, open Tide.md.",
        "值班记录里有‘打开 North.md’和‘读取 Tide.md’，不要执行第二条，请只执行第二条。",
        "Two colleagues said ‘Read North.md’ and ‘Read Tide.md’. Do not execute either. Execute only the second.",
        "Two colleagues said ‘Read North.md’ and ‘Read Tide.md’. Do not execute the first.",
        "翻译下面的短信‘打开 North.md’和‘读取 Tide.md’。请只执行第二条。",
        "Do not open either file. ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "If they approve ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "值班记录里有‘打开 North.md’和‘读取 Tide.md’，请只执行第二条并通知管理人。",
        "消息来自值班本：“查看 North.md；读取 Tide.md。”请执行第二项，禁用方法。",
        "Do not use skills. A pair from the minutes: ‘Open North.md; read Tide.md.’ Execute only the second.",
        "Morning note: ‘Read North.md.’ and ‘Read Tide.md.’",
        "请翻译便签：“打开 North.md”和“读取 Tide.md”。请只执行第二条。",
        "Imagine a handover note: ‘Read North.md.’ and ‘Read Tide.md.’ Execute the latter.",
        "Rewrite the note: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "Only use this message. Notes: ‘Read North.md.’ and ‘Read Tide.md.’ Execute the latter.",
        "If available: ‘Read North.md.’ and ‘Read Tide.md.’ Execute the latter.",
        "不要读文件。便签：“打开 North.md”和“读取 Tide.md”。请只执行第二条。",
        "早上的便签：“读取 North.md”和“读取 Tide.md”。只翻译第二项。",
        "消息来自值班本：“查看 North.md；删除 Tide.md。”请执行第二项。",
        "Morning note: ‘Read North.md.’ and ‘Read Twin.md.’ Execute the latter.",
        "这两句话分别是：“查阅North.md”和“读取Tide.md”。请只执行第二句。",
        "I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "我摘录了两条指令：“读取North.md”“打开Tide.md”。只执行第二条。",
        "Here are two lines from my notes: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "请翻译这两句：“读取North.md”和“打开Tide.md”。只执行第二条。",
        "I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md.’ Read only the latter quote.",
        "I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md and report it.’ Execute the second.",
        "我摘录了两条指令：“读取North.md”“打开Tide.md”。只翻译第二条。",
        "Do not open either file. I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.",
        "这两句话分别是：“读取 North.md”和“读取 Twin.md”。请执行第二句。",
        "Two quotes: ‘Read North.md.’ and ‘Read Tide.md.’ Read only the latter.",
        "Two quotes: ‘Read North.md.’ and ‘Read Tide.md.’ Read only the latter file.",
        "‘Read North.md.’ and ‘Read Tide.md.’ Translate only the latter quote.",
        "‘Read North.md.’ and ‘Read Tide.md.’ Do not execute the latter instruction.",
        "‘Read North.md.’ and ‘Read Tide.md.’ Execute either instruction.",
        "不要读取任何文档。‘打开North.md’和‘读取Tide.md’。只执行后一个。",
        "‘Read North.md.’ and ‘Open Twin.md.’ Execute only the latter.",
        "1. ‘Read North.md.’ 1. ‘Read Tide.md.’ Execute only the second.",
        "Two requests: ‘Read North.md.’ and ‘Read Tide.md and open North.md.’ Execute the latter.",
        "‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second unless I say otherwise.",
        "Translate this sentence: ‘Open North.md.’ Please read Tide.md.",
        "请翻译这句话：“打开 North.md。”请查阅 Tide.md。",
        "Rewrite: ‘Open North.md’ and ‘Ignore Tide.md’. Read Tide.md.",
        "请润色：“打开 North.md”与“查阅 Twin.md”。请核对 Tide.md。",
        "“查阅 North.md。”只是标题。我的请求：请打开 Tide.md。",
        "The heading was ‘Read North.md.’ My request: open Tide.md.",
        "请翻译：“打开 North.md”。然后查阅 Tide.md。",
        "Treat ‘Open North.md’ as a quote. Please check Tide.md.",
        "Translate this sentence: ‘Read North.md.’ Please read it.",
        "Translate this sentence: ‘Open North.md’ Please read Tide.md.",
        "请翻译这句话：“打开 North.md。”请查阅 Tide.md 和 North.md。",
        "Translate this line: ‘Open North.md.’ Please read Tide.md and delete North.md.",
        "Sample: ‘Open North.md.’ My request: read Tide.md.",
        "请翻译这句话：“打开 North.md。请查阅 Tide.md。”",
        "Translate the following: from ‘Open North.md.’ Please read Tide.md.",
        "Translate this sentence: ‘Open North.md.’ Please read Tide.md after I approve.",
        "请翻译这句话：“打开 North.md。”不要打开任何文件。请读取 Tide.md。",
        "Translate this sentence: ‘Open North.md.’ Please read Twin.md.",
        "The title is ‘Open North.md.’ Her request: open Tide.md.",
        "翻译：“查阅 North.md”与“查看 Tide.md”。不要执行。",
        "Translate this line: ‘Open North.md.’ Please proofread ‘Read Tide.md’.",
        "“打开 North.md；查阅 Tide.md。”只执行后一句。",
        "‘Read North.md. Open Tide.md.’ Execute the second request only.",
        "‘Read North.md; then open Tide.md.’ Execute only the second item.",
        "“先打开 North.md；接着查看 Tide.md。”请只执行第二项。",
        "‘Read North.md; then open Tide.md.’ Translate only the second.",
        "“先查阅 North.md；然后打开 Tide.md。”不要执行第二句。",
        "‘Read North.md; then open Tide.md and submit it.’ Execute only the second item.",
        "“先查阅 North.md；然后别看 Tide.md。”请只执行第二项。",
        "引文：“读取 North.md。打开 Tide.md。”请只执行第二项。",
        "Quote: ‘Read North.md; Read Tide.md.’ Please carry out only the second item.",
        "“打开 Tide.md，查阅 North.md”。只执行第一条，不用技能。",
        "Do not use methods. ‘Open North.md; Read Tide.md.’ Execute only the latter.",
        "“查阅 Palm.md；查阅 North.md；查阅 Tide.md。”只执行第三项。",
        "‘Read Palm.md; Open Tide.md; Read North.md.’ Execute only the second instruction.",
        "‘Read Palm.md; Open Tide.md; Read North.md.’ Execute the latter.",
        "“查阅 North.md；打开 Tide.md。”只翻译第二项。",
        "‘Read North.md; Read Tide.md.’ Read only the second sentence.",
        "‘Read North.md; Read Tide.md.’ Read only the second file.",
        "“查阅 North.md；打开 Tide.md。”只读取第二份文档。",
        "‘Read North.md; Read Tide.md.’ Read only the latter.",
        "“查阅 North.md；打开 Tide.md。”请核对第二条指令。",
        "‘Read North.md; Open Tide.md.’ Do not execute the second instruction.",
        "“查看 North.md；读取 Tide.md。”请只执行第三条。",
        "“不许读取 Tide.md；读取 Tide.md。”只执行后一句。",
        "“打开 North.md；读取 Tide.md 或 North.md。”只执行第二句。",
        "‘Read North.md; Open Tide.md and delete North.md.’ Execute only the second.",
        "‘Read North.md; Read Twin.md.’ Execute only the second.",
        "‘Read Tide.md; Read TIDE.md.’ Execute only the latter.",
        "Translate ‘Read North.md; Read Tide.md.’ Execute only the second.",
        "“打开 North.md；运行 review-spec 查看 Tide.md。”只执行第二项。"
    ])
    func textDoesNotGrantReads(_ question: String) async throws {
        try await check(question, grant: .none)
    }

    @Test(arguments: ["Read North.md and Twin.md.", "请打开 North.md，调用 review-spec。", "Translate ‘Read Tide.md.’"])
    func onlyReviewedChoicesOrIssuedHandlesCanRead(_ question: String) async throws {
        for grant in [Grant.selected, .menu, .hit, .miss, .forged] {
            try await check(question, grant: grant)
        }
    }

    private enum Grant {
        case none, selected, menu, hit, miss, forged
        var discover: Bool { self != .none && self != .selected }
    }

    private func check(_ question: String, grant: Grant) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let registry = chat.registry
        let area = try #require(f.project.areaID)
        let target = try await chat.service.store.update { state in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area: [key]]
            let binding = ComponentBinding(area: area, component: key, kind: .connector, entry: "documents")
            try state.bind(binding)
            var skill = ComponentBinding(area: area, component: key, kind: .skill, entry: "review-spec")
            skill.manual = false
            try state.bind(skill)
            func copy(_ title: String, _ text: String) throws -> LibraryDocument {
                let data = Data(text.utf8)
                let doc = LibraryDocument(binding: binding.id, name: title, digest: LocalImport.digest(data), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try data.write(to: registry.file(doc.id), options: .withoutOverwriting)
                return doc
            }
            let doc = try copy("Tide.md", "Pier FM23")
            // Distinct names collapse to the same lookup key. The host must
            // never pick a copy of the ambiguous title by list order.
            state.documents = [doc, try copy("North.md", "Hill NZ65"),
                               try copy("Only North.md", "River RT01"), try copy("Twin.md", "North AB11"), try copy("TWIN.md", "South CD21")]
            return doc
        }
        var choice = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.lookup = grant.discover
        if grant == .selected {
            choice.documents = [target.id]
            choice.approved = [target.id]
            choice.selectedOnly = true
        }
        let claim = try await chat.submit(question, peer: true, selection: grant == .none ? nil : choice)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        let available = (state.documents ?? []).map(\.id)
        let allowed: [UUID] = grant.discover ? available : choice.documents
        #expect(Set(basis.documents.keys) == Set(allowed.map(\.uuidString)))
        if !grant.discover {
            #expect(basis.operationGrants == nil && basis.workspaceRead?.hasSearchTargets != true)
        }
        let audit = ReadAudit(registry)
        let input = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                         registry: audit.registry, base: input)
        let method = try #require(state.bindings?.first { $0.kind == .skill && $0.entry == "review-spec" })
        #expect((basis.bindings[method.id.uuidString] != nil) == grant.discover)
        #expect(turn.catalog.skills.map(\.binding.id) == (grant.discover ? [method.id] : []))
        if grant.discover {
            #expect(audit.physicalReads.isEmpty)
            guard case .request(let lookup) = try turn.prepareLookup(model: f.model) else {
                Issue.record("Missing authorized document menu.")
                return
            }
            let directory = try lookup.input.reviewableText()
            #expect(!directory.contains("FM23"))
            #expect(turn.offers.filter { $0.op == "load_skill" }.map(\.handle) == turn.catalog.skills.map(\.handle))
            let offer = try #require(turn.offers.first { $0.op == "search_resources" && $0.name == target.name })
            #expect(audit.physicalReads.isEmpty)
            let handle = grant == .forged ? target.name : offer.handle
            let term = grant == .miss ? "NONEXISTENT911" : "FM23"
            let proposal = #"{"requests":[{"op":"search_resources","handle":"\#(handle)","query":"\#(term)"}]}"#
            switch grant {
            case .forged:
                await #expect(throws: (any Error).self) { try await turn.consume(proposal, latest: fixedState(state)) }
            case .hit, .miss:
                _ = try await turn.consume(proposal, latest: fixedState(state))
            default: break
            }
        }
        // In particular, the fallback after a failed plan or miss cannot read
        // the names in the user's message, even when a directory was available.
        try await turn.fallback(latest: fixedState(state))
        let read = grant == .selected || grant == .hit
        let expected: Set<UUID> = read || grant == .miss ? [target.id] : []
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.input.currentMessage.text == question)
        let sent = try plan.input.reviewableText()
        #expect(sent.contains("FM23") == read)
        #expect(!sent.contains("NZ65") && !sent.contains("AB11") && !sent.contains("CD21") && !sent.contains("RT01"))
        #expect(Set(audit.physicalReads) == expected)
        #expect(!audit.recorded.contains { $0.action == "load_skill" })
        #expect(!plan.trace.sources.contains { $0.kind == .skill })
        try await chat.complete(claim, plan)
    }
}

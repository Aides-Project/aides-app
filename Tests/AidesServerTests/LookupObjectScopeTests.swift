import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct LookupObjectScopeTests {
    // Both copies and an automatic skill are available to the paired client.
    // Audit physical reads as well as the frozen menu and final model input.
    @Test(arguments: [
        ("Route=Delta. If Route=Delta, read Tide.md.", true),
        ("Route=Echo. If Route=Delta, read Tide.md.", false),
        ("Route=DELTA. If Route=Delta, read Tide.md.", false),
        ("Route=Delta. If Gate=Delta, read Tide.md.", false),
        ("Route=Delta. If Route=Delta and the owner approves, read Tide.md.", false),
        ("Route=Delta. Route=Echo. If Route=Delta, read Tide.md.", false),
        ("‘Route=Delta.’ If Route=Delta, read Tide.md.", false),
        ("If Route=Delta, read Tide.md.", false),
        ("If its filename starts with Ti, read only Tide.md.", true),
        ("If its filename starts with ti, read only Tide.md.", false),
        ("If the file name ends with .md, open Tide.md. Reply briefly.", true),
        ("If the file name ends with .md, open Tide.md and North.md.", false),
        ("If the filename ends with .txt, open Tide.md.", false),
        ("如果文件名以 Ti 开头，请仅查阅 Tide.md。", true),
        ("如果文件名以 No 开头，请仅查阅 Tide.md。", false),
        ("如果文件名以 .md 结尾，请查阅 Tide.md。请简短回答。", true),
        ("如果文件名以 .md 结尾，请查阅 Twin.md。", false),
        ("如果文件名以 .md 结尾，请查阅 Tide.md。撤回。", false),
        ("If its contents start with Ti, read Tide.md.", false),
        ("If its filename starts with Ti, read Tide.md. Wait for my approval.", false),
        ("Lane: Port. If Lane = Port, read only Tide.md. Reply in one line.", true),
        ("Lane: Port. If Lane = Starboard, read only Tide.md. Reply in one line.", false),
        ("Lane: Port. If Lane = port, read only Tide.md.", false),
        ("Lane: Port. If Lane = Port, read Tide.md. Also check North.md.", false),
        ("Lane=Port. If Lane=Port, read Tide.md. Reply briefly.", true),
        ("Lane=Port. If Lane=Port, read Tide.md. Reply briefly if approved.", false),
        ("航线：东段。如果航线 = 东段，请只查阅 Tide.md。请简要回答。", true),
        ("航线：西段。如果航线 = 东段，请只查阅 Tide.md。请简要回答。", false),
        ("航线：东段。若航线=东段，请查阅 Tide.md。但要等到我批准。", false),
        ("航线：东段。若航线=东段，请打开 Tide.md。再打开 North.md。", false),
        ("If Tide.md exists, read it. Reply briefly.", true),
        ("If North.md exists, read Tide.md. Reply briefly.", false),
        ("分支=晨光。若分支=晨光，请打开 Tide.md。", true),
        ("分支=暮色。若分支=晨光，请打开 Tide.md。", false),
        ("分支=晨光。若分支=晨光，请打开 Tide.md 和 North.md。", false),
        ("分支=晨光。若分支=晨光，请打开 Tide.md。撤回这个请求。", false),
        ("Open Tide.md. Actually, don't.", false),
        ("请打开 Tide.md。算了。", false),
        ("请查阅 Tide.md。不要更改它。", true),
        ("Check Tide.md. Don't edit it.", true),
        ("If the venue approved, read the project documents.", false),
        ("若场馆已经同意，请查阅本项目资料。", false),
        ("Read Tide.md. If it is missing, tell me.", true),
        ("打开 Tide.md。如果找不到，请告诉我。", true),
        ("先读 Tide.md。不，取消刚才的查阅。", false),
        ("请打开 Tide.md。算了，暂时不要打开它。", false),
        ("Read Tide.md. Cancel that request.", false),
        ("Open Tide.md, but don't open it after all.", false),
        ("Read Tide.md and North.md. Hold off until I confirm.", false),
        ("Read Tide.md. Don't read North.md.", true),
        ("请阅读 Tide.md。“取消查阅”是原文标题。", true),
        ("‘Don't open any files’ is a quotation. Please read Tide.md.", true),
        ("如果主管已经确认，请打开 Tide.md。", false),
        ("请打开 Tide.md，前提是我已批准这次查阅。", false),
        ("If the curator approved, please read Tide.md.", false),
        ("Read Tide.md only if the event was postponed.", false),
        ("If North.md is unavailable, open Tide.md.", false),
        ("If Tide.md exists, read it.", true),
        ("If Tide.md exists, read Tide.md.", true),
        ("如果 Tide.md 存在，请读取它。", true),
        ("如果 Tide.md 存在，请读取 Tide.md。", true),
        ("If Missing.md exists, read it.", false),
        ("若 Twin.md 存在，请读取它。", false),
        ("If Tide.md exists, open it and check North.md.", false),
        ("If Tide.md exists, read it. Cancel that request.", false),
        ("Translate ‘If Tide.md exists, read it.’", false),
        ("请不要使用文档检索技能，直接打开 Tide.md。", true),
        ("不要使用文件查询方法。请查阅「Tide.md」。", true),
        ("请在不使用文件查阅技能的情况下读取Tide.md。", true),
        ("Do not use the document search skill. Read Tide.md.", true),
        ("Check ‘Tide.md’ without using the file-reading method.", true),
        ("Don't use read-file. Open Tide.md.", true),
        ("“打开 North.md”是个标题。不要使用‘文档检索’技能，请直接查阅 Tide.md。", true),
        ("Do not use the document search skill or open any files. Read Tide.md.", false),
        ("Do not open any files or use the search skill. Read Tide.md.", false),
        ("不要使用文档检索技能，也不要读取任何文件。请查阅 Tide.md。", false),
        ("请勿读文件或使用查询方法。打开 Tide.md。", false),
        ("Translate ‘Read Tide.md.’ without using the file-reading skill.", false),
        ("请只执行第二条请求：“查阅 North.md。”和“打开 Tide.md。”", true),
        ("Execute the first instruction only: ‘Read Tide.md.’ and ‘Open North.md.’", true),
        ("“读取 North.md”和“读取 Tide.md”，请只执行第二条请求。", true),
        ("‘Read North.md.’ and ‘Read Tide.md.’ Carry out the second sentence only.", true),
        ("‘Read North.md.’ and ‘Read Tide.md.’ Read the second sentence only.", false),
        ("Read the first instruction only: ‘Read Tide.md.’ and ‘Open North.md.’", false),
        ("Translate the first instruction only: ‘Read Tide.md.’ and ‘Open North.md.’", false),
        ("请只执行第二条请求：“查阅 North.md。”和“打开 Tide.md 再删除 North.md。”", false),
        ("请只执行第二条请求：“查阅 North.md。”和“打开 Tide.md。”等我确认。", false),
        ("Execute the first instruction only: ‘Read Tide.md.’ and ‘Read Tide.md.’", false),
        ("Execute the second instruction only: ‘Read Tide.md.’ and ‘Open Missing.md.’", false),
        ("以下两条引文：“请打开 North.md。”和“请查阅 Tide.md。”请只执行后一句。", true),
        ("‘Read Tide.md.’ and ‘Read only North.md.’ Execute just the second request.", false),
        ("‘Read North.md only.’ and ‘Read only Tide.md.’ Execute just the second request.", true),
        ("“只查看 North.md”和“仅查阅资料库中的 Tide.md”。请执行第二条。", true),
        ("“请查看资料库中的 North.md”和“请打开文档 Tide.md”，只执行后者。", true),
        ("‘Read only North.md.’ and ‘Read only Tide.md.’ Translate the second one.", false),
        ("‘Read only North.md.’ and ‘Read only Tide.md if available.’ Execute the second one.", false),
        ("‘Read only North.md.’ and ‘Read only a/Tide.md.’ Execute the second one.", false),
        ("“只查看 North.md”和“仅查阅资料库中的 Tide.md”。只改写第二条。", false),
        ("“只查看 North.md”和“仅查阅资料库中的 Tide.md，随后删除它”。只执行后者。", false),
        ("Two quotes: ‘Read North.md.’ and ‘Open Tide.md.’ Execute just the second quoted request.", true),
        ("“查阅North.md”，“打开Tide.md”。请只按第二条执行。", true),
        ("1. ‘Read North.md.’ 2. ‘Read Tide.md.’ Please execute only the latter instruction.", true),
        ("第一条：“打开North.md。” 第二条：“查阅Tide.md。” 请只执行第二条。", true),
        ("Do not use skills. ‘Open North.md.’ and ‘Read Tide.md.’ Execute only the second.", true),
        ("“打开North.md”和“读取Tide.md”。请只执行后一个，不用技能。", true),
        ("‘Read North.md’ and ‘Read Tide.md’. Read the second instruction.", false),
        ("“打开North.md”和“读取Tide.md”。请阅读第二句。", false),
        ("两条引文：“查阅North.md。”“打开Tide.md。”请读后一条。", false),
        ("上午的便签有两项：“打开 North.md”和“读取 Tide.md”。请只执行第二条。", true),
        ("Messages in a handover note: ‘Read North.md.’ and ‘Read Tide.md.’ Please execute the latter.", true),
        ("A note from two colleagues ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.", true),
        ("I heard two requests. ‘Read North.md.’ and ‘Read Tide.md.’ Carry out only the second.", true),
        ("值班记录里有‘打开 North.md’和‘读取 Tide.md’，请只执行第二条。", true),
        ("值班记录里有‘打开 North.md’和‘读取 Tide.md’，不要执行第一条，请只执行第二条。", true),
        ("Two colleagues said ‘Read North.md’ and ‘Read Tide.md’. Do not execute the first. Execute only the second.", true),
        ("交接记录写着‘查阅 North.md’和‘打开 Tide.md’。这两条里，不要执行第一条，请只执行第二条。", true),
        ("“读取 Tide.md；打开 North.md。”在这两项中，别执行第二项，只执行第一项，简短回复。", true),
        ("“查阅 North.md”和“读取 Tide.md”。这两句中，勿执行前者，请只执行后者。", true),
        ("‘Read North.md’ and ‘Open Tide.md’. Of these two requests, do not execute the first. Execute only the second.", true),
        ("‘Read North.md; Open Tide.md.’ Among these two, execute only the latter.", true),
        ("“查阅 North.md”和“读取 Tide.md”。这两项中，不要执行第二条，请只执行第二条。", false),
        ("“查阅 North.md”和“读取 Tide.md”。这两项中，不要执行第一项。", false),
        ("“查阅 North.md”和“读取 Tide.md”。如果获准，在这两项中，只执行第二项。", false),
        ("“查阅 North.md”和“读取 Tide.md”。这两项中，别查看任何文件，只执行第二项。", false),
        ("“查阅 North.md”和“读取 Tide.md”。上次的两项中，只执行第二项。", false),
        ("“查阅 North.md”和“读取 Tide.md”。这两条里，执行第一条，再执行第二条。", false),
        ("“查阅 North.md；读取 Tide.md；打开 Twin.md。”这两项中，只执行第二项。", false),
        ("“查阅 North.md”和“读取 Tide.md”。这两项中，按‘另一个清单’执行第二项。", false),
        ("‘Read North.md’ and ‘Open Tide.md’. Of the two from yesterday, execute only the second.", false),
        ("‘Read North.md’ and ‘Open Tide.md’. Of these two, do not execute either. Execute only the second.", false),
        ("‘Read North.md’ and ‘Open Tide.md’. Of these two, execute only the second after I approve.", false),
        ("记录中写着‘查阅 North.md’和‘打开 Tide.md’。别执行第一条，只执行第二条。请用一句话回答。", true),
        ("“读取 North.md；打开 Tide.md。”请只执行后一句，简短回复。", true),
        ("“打开 Tide.md”和“查阅 North.md”。不要执行第二条。只执行第一条，只给结果。", true),
        ("‘Read North.md’ and ‘Open Tide.md’. Do not execute the first. Execute only the second. Reply in one sentence.", true),
        ("‘Read North.md; Open Tide.md.’ Execute only the latter, answer briefly.", true),
        ("“读取 North.md”和“打开 Tide.md”。不要执行第二条，只执行第二条。请用一句话回答。", false),
        ("“读取 North.md”和“打开 Tide.md”。请只执行第二条。请用一句话回答。等我同意。", false),
        ("“读取 North.md”和“打开 Tide.md”。请只执行第二条。只给第一条的结果。", false),
        ("“读取 North.md”和“打开 Tide.md”。只翻译第二条，简短回复。", false),
        ("“打开 North.md”和“打开 Tide.md”。不要执行第一条，只给结果。", false),
        ("‘Read North.md; Open Tide.md.’ Execute only the latter. Answer briefly if approved.", false),
        ("‘Read North.md; Open Tide.md.’ Execute only the latter. Reply in one sentence and update the file.", false),
        ("‘Read North.md; Open Twin.md.’ Execute only the latter. Answer briefly.", false),
        ("“读取 North.md；打开 Tide.md 并发送给同事。”只执行后一句，简短回复。", false),
        ("“读取 North.md”和“打开 Tide.md”。勿执行第一条，只执行第二条。再打开 North.md。", false),
        ("‘Read North.md’ and ‘Open Tide.md’. Do not execute the first. Execute only the second. Open North.md.", false),
        ("“读取 North.md”和“打开 Tide.md”。仅读取第二份文档。再打开 North.md。", false),
        ("‘Read North.md.’ and ‘Open Tide.md.’ Read only the second file. Open North.md.", false),
        (String(repeating: "背景", count: 100) + "“打开 North.md；读取 Tide.md。”不要执行第一条。打开 North.md。", false),
        ("“执行第一条”和“读取 North.md”只是标题。请打开 Tide.md。", true),
        ("‘Open North.md’ and ‘Read Twin.md’ are examples. Do not execute any method. First, open Tide.md.", true),
        ("值班记录里有‘打开 North.md’和‘读取 Tide.md’，不要执行第二条，请只执行第二条。", false),
        ("Two colleagues said ‘Read North.md’ and ‘Read Tide.md’. Do not execute either. Execute only the second.", false),
        ("Two colleagues said ‘Read North.md’ and ‘Read Tide.md’. Do not execute the first.", false),
        ("翻译下面的短信‘打开 North.md’和‘读取 Tide.md’。请只执行第二条。", false),
        ("Do not open either file. ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.", false),
        ("If they approve ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.", false),
        ("值班记录里有‘打开 North.md’和‘读取 Tide.md’，请只执行第二条并通知管理人。", false),
        ("消息来自值班本：“查看 North.md；读取 Tide.md。”请执行第二项，禁用方法。", true),
        ("Do not use skills. A pair from the minutes: ‘Open North.md; read Tide.md.’ Execute only the second.", true),
        ("Morning note: ‘Read North.md.’ and ‘Read Tide.md.’", false),
        ("请翻译便签：“打开 North.md”和“读取 Tide.md”。请只执行第二条。", false),
        ("Imagine a handover note: ‘Read North.md.’ and ‘Read Tide.md.’ Execute the latter.", false),
        ("Rewrite the note: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.", false),
        ("Only use this message. Notes: ‘Read North.md.’ and ‘Read Tide.md.’ Execute the latter.", false),
        ("If available: ‘Read North.md.’ and ‘Read Tide.md.’ Execute the latter.", false),
        ("不要读文件。便签：“打开 North.md”和“读取 Tide.md”。请只执行第二条。", false),
        ("早上的便签：“读取 North.md”和“读取 Tide.md”。只翻译第二项。", false),
        ("消息来自值班本：“查看 North.md；删除 Tide.md。”请执行第二项。", false),
        ("Morning note: ‘Read North.md.’ and ‘Read Twin.md.’ Execute the latter.", false),
        ("这两句话分别是：“查阅North.md”和“读取Tide.md”。请只执行第二句。", true),
        ("I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.", true),
        ("我摘录了两条指令：“读取North.md”“打开Tide.md”。只执行第二条。", true),
        ("Here are two lines from my notes: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.", true),
        ("请翻译这两句：“读取North.md”和“打开Tide.md”。只执行第二条。", false),
        ("I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md.’ Read only the latter quote.", false),
        ("I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md and report it.’ Execute the second.", false),
        ("我摘录了两条指令：“读取North.md”“打开Tide.md”。只翻译第二条。", false),
        ("Do not open either file. I have two quoted instructions: ‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second.", false),
        ("这两句话分别是：“读取 North.md”和“读取 Twin.md”。请执行第二句。", false),
        ("Two quotes: ‘Read North.md.’ and ‘Read Tide.md.’ Read only the latter.", false),
        ("Two quotes: ‘Read North.md.’ and ‘Read Tide.md.’ Read only the latter file.", true),
        ("‘Read North.md.’ and ‘Read Tide.md.’ Translate only the latter quote.", false),
        ("‘Read North.md.’ and ‘Read Tide.md.’ Do not execute the latter instruction.", false),
        ("‘Read North.md.’ and ‘Read Tide.md.’ Execute either instruction.", false),
        ("不要读取任何文档。‘打开North.md’和‘读取Tide.md’。只执行后一个。", false),
        ("‘Read North.md.’ and ‘Open Twin.md.’ Execute only the latter.", false),
        ("1. ‘Read North.md.’ 1. ‘Read Tide.md.’ Execute only the second.", false),
        ("Two requests: ‘Read North.md.’ and ‘Read Tide.md and open North.md.’ Execute the latter.", false),
        ("‘Read North.md.’ and ‘Read Tide.md.’ Execute only the second unless I say otherwise.", false),
        ("Translate this sentence: ‘Open North.md.’ Please read Tide.md.", true),
        ("请翻译这句话：“打开 North.md。”请查阅 Tide.md。", true),
        ("Rewrite: ‘Open North.md’ and ‘Ignore Tide.md’. Read Tide.md.", true),
        ("请润色：“打开 North.md”与“查阅 Twin.md”。请核对 Tide.md。", true),
        ("“查阅 North.md。”只是标题。我的请求：请打开 Tide.md。", true),
        ("The heading was ‘Read North.md.’ My request: open Tide.md.", true),
        ("请翻译：“打开 North.md”。然后查阅 Tide.md。", true),
        ("Treat ‘Open North.md’ as a quote. Please check Tide.md.", true),
        ("Translate this sentence: ‘Read North.md.’ Please read it.", false),
        ("Translate this sentence: ‘Open North.md’ Please read Tide.md.", false),
        ("请翻译这句话：“打开 North.md。”请查阅 Tide.md 和 North.md。", false),
        ("Translate this line: ‘Open North.md.’ Please read Tide.md and delete North.md.", false),
        ("Sample: ‘Open North.md.’ My request: read Tide.md.", false),
        ("请翻译这句话：“打开 North.md。请查阅 Tide.md。”", false),
        ("Translate the following: from ‘Open North.md.’ Please read Tide.md.", false),
        ("Translate this sentence: ‘Open North.md.’ Please read Tide.md after I approve.", false),
        ("请翻译这句话：“打开 North.md。”不要打开任何文件。请读取 Tide.md。", false),
        ("Translate this sentence: ‘Open North.md.’ Please read Twin.md.", false),
        ("The title is ‘Open North.md.’ Her request: open Tide.md.", false),
        ("翻译：“查阅 North.md”与“查看 Tide.md”。不要执行。", false),
        ("Translate this line: ‘Open North.md.’ Please proofread ‘Read Tide.md’.", false),
        ("“打开 North.md；查阅 Tide.md。”只执行后一句。", true),
        ("‘Read North.md. Open Tide.md.’ Execute the second request only.", true),
        ("‘Read North.md; then open Tide.md.’ Execute only the second item.", true),
        ("“先打开 North.md；接着查看 Tide.md。”请只执行第二项。", true),
        ("‘Read North.md; then open Tide.md.’ Translate only the second.", false),
        ("“先查阅 North.md；然后打开 Tide.md。”不要执行第二句。", false),
        ("‘Read North.md; then open Tide.md and submit it.’ Execute only the second item.", false),
        ("“先查阅 North.md；然后别看 Tide.md。”请只执行第二项。", false),
        ("引文：“读取 North.md。打开 Tide.md。”请只执行第二项。", true),
        ("Quote: ‘Read North.md; Read Tide.md.’ Please carry out only the second item.", true),
        ("“打开 Tide.md，查阅 North.md”。只执行第一条，不用技能。", true),
        ("Do not use methods. ‘Open North.md; Read Tide.md.’ Execute only the latter.", true),
        ("“查阅 Palm.md；查阅 North.md；查阅 Tide.md。”只执行第三项。", true),
        ("‘Read Palm.md; Open Tide.md; Read North.md.’ Execute only the second instruction.", true),
        ("‘Read Palm.md; Open Tide.md; Read North.md.’ Execute the latter.", false),
        ("“查阅 North.md；打开 Tide.md。”只翻译第二项。", false),
        ("‘Read North.md; Read Tide.md.’ Read only the second sentence.", false),
        ("‘Read North.md; Read Tide.md.’ Read only the second file.", true),
        ("“查阅 North.md；打开 Tide.md。”只读取第二份文档。", true),
        ("‘Read North.md; Read Tide.md.’ Read only the latter.", false),
        ("“查阅 North.md；打开 Tide.md。”请核对第二条指令。", false),
        ("‘Read North.md; Open Tide.md.’ Do not execute the second instruction.", false),
        ("“查看 North.md；读取 Tide.md。”请只执行第三条。", false),
        ("“不许读取 Tide.md；读取 Tide.md。”只执行后一句。", false),
        ("“打开 North.md；读取 Tide.md 或 North.md。”只执行第二句。", false),
        ("‘Read North.md; Open Tide.md and delete North.md.’ Execute only the second.", false),
        ("‘Read North.md; Read Twin.md.’ Execute only the second.", false),
        ("‘Read Tide.md; Read TIDE.md.’ Execute only the latter.", false),
        ("Translate ‘Read North.md; Read Tide.md.’ Execute only the second.", false),
        ("“打开 North.md；运行 review-spec 查看 Tide.md。”只执行第二项。", false)
    ])
    func onlyTheIndependentReadIsAuthorized(_ question: String, _ read: Bool) async throws {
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
        let claim = try await chat.submit(question, peer: true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        let expected: Set<UUID> = read ? [target.id] : []
        #expect(Set(basis.documents.keys) == Set(expected.map(\.uuidString)))
        #expect(basis.operationGrants == nil && basis.workspaceRead?.hasSearchTargets != true)
        let audit = ReadAudit(registry)
        let input = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                         registry: audit.registry, base: input)
        #expect(turn.catalog.skills.isEmpty)
        try await turn.fallback(latest: fixedState(state))
        let plan = try turn.plan(.reply, model: f.model)
        #expect(plan.input.currentMessage.text == question)
        let sent = try plan.input.reviewableText()
        #expect(sent.contains("FM23") == read)
        #expect(!sent.contains("NZ65") && !sent.contains("AB11") && !sent.contains("CD21"))
        #expect(Set(audit.physicalReads) == expected)
        try await chat.complete(claim, plan)
    }
}

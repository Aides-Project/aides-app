import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct SubagentPagedScopeTests {
    private func list(_ name: String, _ noun: String, explicit: Bool = true, revision: Int? = 9) -> ComponentContextRead {
        let binding = ComponentBinding(area: UUID(), component: name, kind: .connector, entry: "list")
        let descriptor = CJ.object([
            "effects": .array([.string("read")]),
            "execution": .object(["adapter": .string("storage"), "action": .string("list")]),
            "input": .object(["properties": .object(["limit": .object(["type": .string("integer")])])])
        ])
        var read = ComponentContextRead(binding: binding, id: "list", handle: name, title: name,
            parameters: "", revision: revision, choiceTitle: name, component: name, searchable: name,
            effects: "read", descriptor: descriptor, explicit: explicit)
        read.localListNoun = noun
        read.listStringFields = ["title", "body"]
        return read
    }

    private let plain = "Read Notes and Tasks in pages of two until the end. Give only the titles that appear in both lists and the ones unique to each."

    @Test(arguments: [
        "Compare Notes and Tasks yourself, two rows per page until the last page. Return only common titles and titles unique to each list.",
        "No subagents. Read Tasks and Notes page by page. Two entries per page. Keep reading until there are no more rows. Report shared and unique titles.",
        "On your own, check Tasks and Notes. Read each list in batches of 2 through the final page. List only shared and unique titles.",
        "请你自己分别查笔记和任务，每页两条，翻到末页。只列出共同标题和各自独有的标题。",
        "不用助手。任务和笔记都逐页读，每页取 2 条，直到末页。仅返回共有标题和各自独有的标题。"
    ])
    func solo(_ question: String) throws {
        #expect(ListTitleComparison.declinesDelegation(question))
        try checkPair(question)
    }

    @Test(arguments: [
        "Use two assistants, one for Notes and one for Tasks. Two records at a time. Continue to the end. Only list titles unique to Notes, titles unique to Tasks, and the shared titles.",
        "Have one assistant read Notes and a second read Tasks. Page through each list two records at a time. Report all titles, grouped into shared and unique. Do not include other columns.",
        "Ask two assistants to independently compare Notes and Tasks. Use pages of 2 until both lists are exhausted. Show just common titles and unique titles for each list.",
        "请让两个助手分别读完任务和笔记，每页取两条，直到最后一页。只输出两个列表共有的标题，以及各自独有的标题。",
        "让一个助手查笔记，另一个查任务。每页各读2条，读到最后一页。只列出共同标题、笔记独有的标题和任务独有的标题。",
        "请按每页2条读取任务和笔记，直至末页。仅列出共同标题及各自独有的标题。",
        "每个列表每页两条。列出任务和笔记的标题。哪些标题两个列表都有，哪些各自独有？"
    ])
    func independentPhrases(_ question: String) throws {
        #expect(!ListTitleComparison.declinesDelegation(question))
        try checkPair(question)
    }

    private func checkPair(_ question: String) throws {
        let tasks = list("Tasks", "任务")
        let notes = list("Notes", "笔记", revision: 12)
        for lists in [[tasks, notes], [notes, tasks]] {
            let limits = ReadConditions(question, operations: lists)
            let pair = try #require(limits.titleComparison)
            #expect(pair.revisions == [tasks.location: 9, notes.location: 12])
            #expect(pair.width == 2 && limits.readOnly && !limits.forbidden)
            #expect(ListTitleComparison.requested(question, lists: lists))
            for op in lists {
                #expect(limits.permitsPage(op, input: .object(["limit": .int(2)])))
                #expect(!limits.permitsPage(op, input: .object(["limit": .int(100)])))
                #expect(!limits.permitsPage(op, input: .object(["limit": .int(2), "offset": .int(2)])))
                #expect(!limits.permitsPage(op, input: .object(["limit": .int(2), "filter": .object([:])])))
            }
        }
    }

    @Test func pageSizeIsNotARowLimitOrSourceGrant() throws {
        try checkPair(plain)
        let tables = [list("Tasks", "任务"), list("Notes", "笔记")]
        for suffix in [" Stop after two rows.", " Only the first page.", " Use two pages total.",
                       " Use pages of two.", " Four per page.", " Only Tasks.", " Also show status.",
                       " If you need to, skip Notes.", " Don't read Notes.", " Check Calendar.",
                       " 只看前两条。", " 还要读正文。", " 每页三条。", " 别查任务。"] {
            let limits = ReadConditions(plain + suffix, operations: tables)
            #expect(limits.forbidden && limits.titleComparison == nil, "\(suffix)")
        }
        for changed in ["pages of 0", "pages of 501", "pages of -2", "the first two rows", "two pages",
                        "pages of two or three", "pages of two only", "pages of two if confirmed"] {
            let question = plain.replacingOccurrences(of: "pages of two", with: changed)
            #expect(ListTitleComparison.stride(question, lists: tables) == nil)
        }
        for text in ["No helpers. Have two assistants read Tasks and Notes. Two per page. List shared titles.",
                     "“Read Tasks and Notes.” Two per page until the last page. Show only shared titles.",
                     "请你自己检查笔记和任务，每页两条，直到末页。只要标题。请让两个助手分别查。",
                     "查任务和笔记，每页两条。只列共有标题。再查另一份表。"] {
            #expect(ReadConditions(text, operations: tables).forbidden)
        }
    }

    @Test func everyAddressMustBeUniqueExplicitAndCurrent() {
        let tasks = list("Tasks", "任务")
        let notes = list("Notes", "笔记")
        var sameAlias = notes
        sameAlias.connectorName = "Tasks"
        var hidden = notes
        hidden.privateDataset = true
        var noTitle = notes
        noTitle.listStringFields = ["body"]
        for offers in [[tasks], [tasks, tasks], [tasks, notes, notes], [tasks, sameAlias], [tasks, hidden],
                       [tasks, noTitle], [tasks, list("Notes", "笔记", revision: nil)],
                       [tasks, list("Notes", "笔记", explicit: false)]] {
            #expect(ReadConditions(plain, operations: offers).forbidden)
        }
        for name in ["Tasks", "Other", "NotesArchive"] {
            let query = plain.replacingOccurrences(of: "Notes", with: name)
            #expect(ReadConditions(query, operations: [tasks, notes]).forbidden)
        }
    }
}

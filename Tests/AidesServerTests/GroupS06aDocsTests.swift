import AidesCore
import Foundation
import Testing
@testable import AidesServer

actor FeishuDocumentReplay {
    enum State { case normal, interrupted, stale, misdirected }
    let mode: State
    var posts = 0
    init(_ mode: State = .normal) { self.mode = mode }

    static func revision(_ n: Int) -> CJ {
        .object(["document":.object(["document_id":.string("doc"),"title":.string("Weekly"),"revision_id":.int(n)])])
    }
    static var block: CJ {
        let run = CJ.object(["text_run":.object(["content":.string("Follow up")])])
        return .object(["block_id":.string("p1"),"parent_id":.string("doc"),"block_type":.int(2),
                        "text":.object(["elements":.array([run])])])
    }

    func reply(_ command: ServiceCommand, _ path: [String], _ query: [URLQueryItem]) throws -> CJ {
        let root = ["docx","v1","documents","doc"]
        switch command {
        case .get:
            if path == ["drive","v1","files"] { return FeishuFixture.files([FeishuFixture.file()]) }
            if path == root { return Self.revision(posts == 0 && mode != .stale ? 7 : 8) }
            guard path == root + ["blocks","p1"] else { throw ComponentAdapterError.denied }
            #expect(query == [.init(name:"document_revision_id",value:posts > 0 ? "8" : "7")])
            var block = Self.block.objectValue ?? [:]
            if mode == .misdirected { block["parent_id"] = .string("wrong") }
            return .object(["block":.object(block)])
        case .post(let body):
            #expect(path == root + ["blocks","doc","children"])
            #expect(query.contains(.init(name:"document_revision_id",value:"7")))
            #expect(query.contains { $0.name == "client_token" && UUID(uuidString:$0.value ?? "") != nil })
            #expect(body["index"] == .int(-1))
            #expect(body["children"]?.arrayValue?.first?["text"] == Self.block["text"])
            posts += 1
            if mode == .interrupted { throw ComponentAdapterError.unknown }
            return .object(["children":.array([Self.block]),"document_revision_id":.int(8)])
        default: throw ComponentAdapterError.denied
        }
    }
}

struct GroupS06aDocsTests {
    typealias F = FeishuFixture
    typealias Replay = FeishuDocumentReplay
    func file() throws -> LarkFile { try LarkFile(F.file(),region:.feishu,folder:"folder") }

    @Test func readsAtRevisionAndDoesNotResolveMentions() async throws {
        let api = try F.api("blocks",["file":"doc","page":"2"]) { _,path,items in
            if path == ["drive","v1","files"] { return F.files([F.file()]) }
            if path.last == "doc" { return Replay.revision(7) }
            #expect(path == ["docx","v1","documents","doc","blocks"])
            #expect(items.contains(.init(name:"document_revision_id",value:"7")))
            if !items.contains(.init(name:"page_token",value:"next")) {
                return .object(["items":.array([Replay.block]),"has_more":.bool(true),"page_token":.string("next")])
            }
            let name = CJ.object(["text_run":.object(["content":.string("Hello")])])
            let mention = CJ.object(["mention_user":.object(["user_id":.string("private")])])
            let heading = CJ.object(["block_id":.string("h1"),"block_type":.int(3),
                                     "heading1":.object(["elements":.array([name,mention])])])
            return .object(["items":.array([heading]),"has_more":.bool(false)])
        }
        let page = try await api.blocks(file())
        #expect(page["revision"] == .string("7"))
        #expect(page["items"]?.arrayValue?.first?["title"] == .string("Hello…"))
        #expect(page["items"]?.arrayValue?.first?["link"] == .string("https://org.feishu.cn/docx/doc#h1"))
        #expect(page["items"]?.arrayValue?.first?["type"] == .string("heading"))
    }

    @Test func approvalAndReadback() async throws {
        let replay = Replay()
        let read = try F.api("blocks",["file":"doc","block":"p1"]) { try await replay.reply($0,$1,$2) }
        let result = try await read.blocks(file())
        let version = try #require(result["version"]?.stringValue)
        let draft = ["file":"doc","document":"Weekly","revision":"7","version":version,"text":"Follow up"]
        let api = try F.api("append",draft) { try await replay.reply($0,$1,$2) }
        let receipt = try await api.append(file())
        #expect(receipt["verified"] == .bool(true) && receipt["id"] == .string("p1"))
        #expect(receipt["revision"] == .string("8") && receipt["version"] != .string(version))
        await #expect(throws: ComponentAdapterError.conflict) { try await api.append(file()) }
        #expect(await replay.posts == 1)
    }

    @Test func conflictAndUnknown() async throws {
        let doc = try LarkDocument(Replay.revision(7),file:file(),api:F.api("blocks",["file":"doc"]))
        let draft = ["file":"doc","document":"Weekly","revision":"7","version":doc.version,"text":"Follow up"]
        for mode in [Replay.State.stale,.interrupted,.misdirected] {
            let replay = Replay(mode)
            let api = try F.api("append",draft) { try await replay.reply($0,$1,$2) }
            let expected: ComponentAdapterError = mode == .stale ? .conflict : .unknown
            await #expect(throws: expected) { try await api.append(file()) }
            #expect(await replay.posts == (mode == .stale ? 0 : 1))
        }
        let other = Replay()
        let rebound = try F.api("append",draft,subject:"tenant:ou_456") { try await other.reply($0,$1,$2) }
        await #expect(throws: ComponentAdapterError.conflict) { try await rebound.append(file()) }
        #expect(await other.posts == 0)
    }
}

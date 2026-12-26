import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoServiceCommandTests {
    @Test func dropboxIdentityAndPreviewAreNarrow() throws {
        let api = try ServiceEndpoint(official: "https://api.dropboxapi.com")
        let who = ["2", "users", "get_current_account"]
        let plan = try ServiceCommand.query(.null).prepare(on: api, path: who, action: "read", headers: [:], profile: "dropbox")
        #expect(plan.body == Data("null".utf8) && !plan.mutating)
        #expect(throws: ComponentAdapterError.denied) {
            try ServiceCommand.query(.object([:])).prepare(on: api, path: who, action: "read", headers: [:], profile: "dropbox")
        }
        let target = try ServiceEndpoint(official: "https://content.dropboxapi.com")
        let range = ["Range": "bytes=0-255"]
        let preview = try ServiceCommand.dropboxDownload(.object(["path": .string("/file")])).prepare(
            on: target, path: ["2", "files", "download"], action: "read", headers: range, profile: "dropbox")
        #expect(preview.headers["range"] == "bytes=0-255")
        #expect(throws: ComponentAdapterError.denied) {
            try ServiceCommand.query(.null).prepare(on: api, path: who, action: "read", headers: range, profile: "dropbox")
        }
    }

    @Test func fixedQueryCannotBecomeWrite() throws {
        let target = try ServiceEndpoint(official: "https://api.dropboxapi.com")
        let query = ServiceCommand.query(.object(["path": .string("/fixture")]))
        let plan = try query.prepare(on: target, path: ["2", "files", "list_folder"],
                                     action: "read", headers: [:], profile: "dropbox")
        #expect(!plan.mutating && plan.method == "POST")
        #expect(throws: ComponentAdapterError.denied) {
            try query.prepare(on: target, path: ["2", "files", "delete_v2"],
                              action: "read", headers: [:], profile: "dropbox")
        }
        let content = try ServiceEndpoint(official: "https://content.dropboxapi.com")
        let download = ServiceCommand.dropboxDownload(.object(["path": .string("/文件")]))
        let response = try download.prepare(on: content, path: ["2", "files", "download"],
                                            action: "read", headers: [:], profile: "dropbox")
        #expect(response.headers["dropbox-api-arg"]?.contains("\\u6587") == true)
        #expect(throws: ComponentAdapterError.denied) {
            try download.prepare(on: content, path: ["2", "files", "upload"],
                                 action: "read", headers: [:], profile: "dropbox")
        }
    }

    @Test func uploadRequiresCreateAndCannotInjectFields() throws {
        let target = try ServiceEndpoint(bound: "https://paper.test/tenant", privateNetwork: false)
        let path = ["api", "documents", "post_document"]
        #expect(try target.url(segments: path, trailingSlash: true).absoluteString ==
                "https://paper.test/tenant/api/documents/post_document/")
        let upload = ServiceCommand.paperlessUpload(name: "file.pdf", mime: "application/pdf", data: Data([1]), tag: 73)
        let plan = try upload.prepare(on: target, path: path, action: "create", headers: [:], profile: "paperless")
        let wire = String(decoding: try #require(plan.body), as: UTF8.self)
        #expect(wire.contains("name=\"tags\"\r\n\r\n73\r\n--"))
        for (name, action, tag) in [("file.pdf", "read", 3), ("file\r\nx: test", "create", 3),
                                    ("file.pdf", "create", 0), ("file.pdf", "create", Int.max)] {
            let command = ServiceCommand.paperlessUpload(name: name, mime: "application/pdf", data: Data([1]), tag: tag)
            #expect(throws: ComponentAdapterError.denied) {
                try command.prepare(on: target, path: path, action: action, headers: [:], profile: "paperless")
            }
        }
    }

    @Test func linearMutationRequiresApprovedWrite() throws {
        let target = try ServiceEndpoint(official: "https://api.linear.app")
        let command = ServiceCommand.graphqlMutation("mutation Create { issueCreate { success } }", variables: .object([:]))
        #expect(throws: ComponentAdapterError.denied) {
            try command.prepare(on: target, path: ["graphql"], action: "read", headers: [:], profile: "linear")
        }
        #expect(try command.prepare(on: target, path: ["graphql"], action: "create",
                                    headers: [:], profile: "linear").mutating)
    }
}

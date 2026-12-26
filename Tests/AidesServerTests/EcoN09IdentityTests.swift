import AidesCore
import Testing
@testable import AidesServer

struct EcoN09IdentityTests {
    @Test func accountNamespaceAndSubfolderAreIndependentGrants() throws {
        let root = try DropboxRoot("dbid:alpha/123/id:project",subject:"dbid:alpha")
        func me(_ user:String, _ home:String) -> CJ {
            .object(["account_id":.string(user),"name":.string("Same name"),
                     "root_info":.object(["home_namespace_id":.string(home)])])
        }
        try root.verify(me("dbid:alpha","123"))
        #expect(throws:ComponentAdapterError.denied) { try root.verify(me("dbid:other","123")) }
        #expect(throws:ComponentAdapterError.denied) { try root.verify(me("dbid:alpha","124")) }
        #expect(try root.chain("id:a/id:b") == ["id:a","id:b"])
        for path in ["id:project","id:a/id:a","id:a/..","/tmp","id:foo/","https://invalid","id:x%2fy"] {
            #expect(throws:ComponentAdapterError.denied) { try root.chain(path) }
        }
        for resource in ["dbid:other/123/id:project","dbid:alpha/123/","dbid:alpha/123/id:x/extra","/123/id:x"] {
            #expect(throws:ComponentAdapterError.denied) { try DropboxRoot(resource,subject:"dbid:alpha") }
        }
    }
}

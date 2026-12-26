import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN02LibraryTests {
    @Test func selectorsAndKeys() throws {
        let draft = CJ.object(["resource":.string("users/17")])
        for selector in [nil, "users/017", "groups/17", "users/17/../groups/9", "users/17?x=1"] {
            #expect(throws: ComponentAdapterError.denied) { try ZoteroLibrary(selector, input:draft, writing:true) }
        }
        #expect(throws: ComponentAdapterError.denied) { try ZoteroLibrary("users/17",input:.object([:]),writing:true) }
        #expect(throws: ComponentAdapterError.invalid) { try ZoteroLibrary.key("A0B12345") }
        #expect(try ZoteroLibrary.key("ABCD2345") == "ABCD2345")
        #expect(ZoteroLibrary.doi(" HTTPS://doi.org/10.1234/Test ") == "10.1234/test")
        #expect(ZoteroLibrary.doi("doi: 10.1234/test") == "10.1234/test")
        #expect(ZoteroLibrary.doi("10.1234/part 2") == nil)
        #expect(try ZoteroLibrary.plain("<i>Test</i> &amp; <a href='https://invalid'>text</a>") == "Test & text")
    }

    @Test func keyScopesAndGroupRoleAreIndependent() throws {
        let key = CJ.object(["userID":.int(17),"access":.object([
            "user":.object(["library":.bool(true)]),
            "groups":.object(["all":.object(["library":.bool(true),"write":.bool(true)]),
                              "42":.object(["library":.bool(true),"write":.bool(false)])])])])
        let own = try ZoteroLibrary("users/17",input:.object([:]),writing:false)
        try own.verify(key,subject:"17",operation:"search",writing:false)
        for op in ["notes","attachments","edit"] {
            #expect(throws: ComponentAdapterError.denied) {
                try own.verify(key,subject:"17",operation:op,writing:op == "edit")
            }
        }
        #expect(throws: ComponentAdapterError.denied) { try own.verify(key,subject:"41",operation:"search",writing:false) }
        let group = try ZoteroLibrary("groups/42",input:.object([:]),writing:false)
        #expect(throws: ComponentAdapterError.denied) { try group.verify(key,subject:"17",operation:"edit",writing:true) }
        let info = CJ.object(["id":.int(42),"data":.object(["libraryEditing":.string("admins"),
            "admins":.array([.int(51)]),"members":.array([.int(17)])])])
        #expect(throws: ComponentAdapterError.denied) { try group.verifyGroupWrite(info,subject:"17") }
        try group.verifyGroupWrite(info,subject:"51")
    }
}

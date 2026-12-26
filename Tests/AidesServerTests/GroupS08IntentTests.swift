import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS08IntentTests {
    static let stamp = String(repeating:"a",count:64)
    static let draft: [String:CJ] = ["resource":.string("14"),"title":.string("Brief"),
        "body":.string("1 & 2\n<script>alert(1)</script>"), "labels":.string("Note, 草稿")]
    static let approval: [String:CJ] = ["author":.string("012"),"domain":.string("site.example"),
        "version":.string(stamp)]
    static let publish: [String:CJ] = ["zone":.string("America/New_York"),"audience":.string("public")]

    static func intent(_ op: String, _ fields: [String:CJ], caller: String = "view",
                       scopes: Set<String> = ["read","write"], binding: String = "local") throws -> BloggerIntent {
        try BloggerIntent(op,input:.object(fields),selector:op == "blogs" ? nil : "14",
            settings:.object(["resources":.array([.string("14"),.string("22")])]),caller:caller,
            scopes:scopes,subject:"verified",binding:binding)
    }

    @Test func scopedRoutes() throws {
        #expect(BloggerIntent.routes.count == 9)
        for route in BloggerIntent.routes {
            #expect(route.uses == [.display])
            #expect(route.methods == ["oauth"])
            #expect(route.profile == "blogger" && route.origin == "https://www.googleapis.com")
            #expect(route.scopes == (route.action == "read" ? ["read"] : ["read","write"]))
            #expect(!route.callers.contains("agent"))
        }
        _ = try Self.intent("blogs",[:],scopes:["read"])
        let resource: [String:CJ] = ["resource":.string("14")]
        _ = try Self.intent("queue",resource,caller:"widget")
        #expect(throws:ComponentAdapterError.denied) { try Self.intent("posts",resource,caller:"widget") }
        #expect(throws:ComponentAdapterError.denied) { try Self.intent("posts",["resource":.string("22")]) }
        #expect(throws:ComponentAdapterError.denied) { try Self.intent("create",Self.draft,scopes:["read"]) }
        #expect(throws:ComponentAdapterError.denied) { try Self.intent("blogs",["url":.string("https://bad.example")]) }
        #expect(throws:ComponentAdapterError.invalid) {
            try Self.intent("detail",["resource":.string("14"),"id":.string("../15")])
        }
    }

    @Test func escapeMarkupAndRejectMisleadingApproval() throws {
        let draft = try BloggerDraft(.object(Self.draft))
        #expect(draft.html == "<p>1 &amp; 2<br />&lt;script&gt;alert(1)&lt;/script&gt;</p>")
        #expect(draft.labels == ["Note","草稿"])
        var fields = Self.draft.merging(Self.approval) { _,b in b }
        let intent = try Self.intent("create",fields)
        let text = try draft.review(intent,account:"Test",now:.now)
        #expect(text.contains("site.example #14") && text.contains("#012") && text.contains("Brief"))
        fields["domain"] = .string("site.example@evil.example")
        #expect(throws:ComponentAdapterError.invalid) { try Self.intent("create",fields) }
        for bad in ["\u{202E}hidden","",String(repeating:"x",count:8193)] {
            fields["body"] = .string(bad)
            #expect(throws:ComponentAdapterError.invalid) { try BloggerDraft(.object(fields)) }
        }
    }

    @Test func scheduleRequiresPreciseZoneAndAudience() throws {
        var fields = Self.draft.merging(Self.approval) { _,b in b }.merging(Self.publish) { _,b in b }
        fields["id"] = .string("89")
        func scheduled(_ time: String) throws -> String? {
            fields["when"] = .string(time)
            return try Self.intent("schedule",fields).schedule(now:Date(timeIntervalSince1970:0))
        }
        #expect(throws:ComponentAdapterError.invalid) { try scheduled("2027-03-14T02:30:00-05:00") }
        #expect(try scheduled("2027-11-07T01:30:00-04:00") == "2027-11-07T05:30:00Z")
        #expect(try scheduled("2027-11-07T01:30:00-05:00") == "2027-11-07T06:30:00Z")
        fields["audience"] = .string("private")
        #expect(throws:ComponentAdapterError.denied) { try scheduled("2027-11-07T01:30:00-05:00") }
    }
}

extension GroupS08IntentTests {
    @Test func googleProductScopeAndOldPackageIsolation() throws {
        let product = EcosystemGoogleOAuth.Product.blogger
        #expect(!product.supportsAgent && product.component == "blogger")
        #expect(product.origin(agent:false) == BloggerIntent.origin)
        #expect(product.permissions == ["read":"https://www.googleapis.com/auth/blogger.readonly",
                                         "write":"https://www.googleapis.com/auth/blogger"])
        #expect(EcosystemGoogleOAuth.Product.reviewed("bloggeragent") == nil)
        func contract(_ entry: String, _ profile: String) -> CJ {
            .object(["connections":.array([.object(["id":.string(entry),"origin":.string(BloggerIntent.origin)])]),
                     "operations":.array([.object(["id":.string("list"),"connection":.string(entry),
                        "availability":.array([.string("view")]),"execution":.object(["capability":.string("service"),
                            "adapter":.string("host"),"action":.string("read"),"profile":.object(["id":.string(profile)])])])])])
        }
        for entry in ["blogger","googlecalendar","searchconsole"] {
            try GoogleDriveContract.validate(contract(entry,entry),entry:entry,minimum:"0.8.3")
            let other = entry == "blogger" ? "googlecalendar" : "blogger"
            #expect(throws:StorageError.self) {
                try GoogleDriveContract.validate(contract(entry,other),entry:entry,minimum:"0.8.3")
            }
        }
    }
}

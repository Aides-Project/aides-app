import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct OfficialInstallTests {
    private typealias JSON = ComponentJSON
    private let device = UUID()
    private let workspace = UUID()
    private let installation = UUID()
    private let generation = UUID()
    private let target = OfficialInstallRequest(id: "library")

    @Test func acceptsOnlySingleCanonicalShortID() throws {
        for id in ["library","a","review-spec","github_42",String(repeating:"a",count:64)] {
            let url = try #require(URL(string: "aides://install/" + id))
            #expect(OfficialInstallRequest.link(url)?.id == id)
        }
        for path in ["", "Install/library", "install/", "install//library","install/Library",
                     "install/library/", "install/library/1.0.0", "install/%6cibrary", "install/library%2Fbeta",
                     "install/a%00b", "install/library?version=latest","install/library#approved",
                     "install/library?", "install/library#", "user@install/library", "install:443/library",
                     "install/123", "install/../library", "install/" + String(repeating:"a",count:65)] {
            if let url = URL(string:"aides://" + path) { #expect(OfficialInstallRequest.link(url) == nil, "\(path)") }
        }
        #expect(OfficialInstallRequest.link(try #require(URL(string:"https://install/library"))) == nil)
        #expect(AidesSite.page("docs/getting-started", language:.simplifiedChinese).absoluteString == "https://aides.dev/zh/docs/getting-started")
        #expect(AidesSite.page("marketplace", language:.english).absoluteString == "https://aides.dev/marketplace")
        #expect(AidesSite.source("test/abc?token=1") == nil)
    }

    @Test func coldLaunchDeduplicatesAndDoesNotSurviveWorkspaceChanges() {
        var queue = OfficialInstallQueue()
        queue.open(target, restored: false, connected: false)
        #expect(queue.review == nil)
        queue.restored(connected: false)
        queue.restored(connected: true)
        #expect(queue.review == nil)
        queue.open(target, restored: false, connected: false)
        queue.open(OfficialInstallRequest(id: "github"), restored: false, connected: false)
        queue.restored(connected: true)
        #expect(queue.review == target)
        queue.open(OfficialInstallRequest(id: "github"), restored: true, connected: true)
        #expect(queue.review == target)
        queue.invalidate()
        queue.open(target, restored: true, connected: false)
        #expect(queue.review == nil)
        queue.open(target, restored: true, connected: true)
        #expect(queue.review == target)
        queue.invalidate()
        #expect(queue.review == nil)
    }

    private var item: JSON {
        .object(["id": .string(installation.uuidString),"generation": .string(generation.uuidString),
                 "official":.bool(true),"source":.string("github"),"ownerID":.number(368857922),
                 "repositoryID":.number(123),"manifest":.object(["id":.string("library")])])
    }

    private var entry: JSON {
        .object(["id":.string("library"), "repository":.string("Aides-Project/comp-library"),
                 "version":.string("1.0.0"), "ownerID":.number(368857922),"repositoryID":.number(123)])
    }

    private func index(_ status: String, cached: Bool = false) -> JSON {
        var selection: [String:JSON] = ["status": .string(status)]
        if status != "installable" {
            selection["installation"] = item["id"]
            selection["generation"] = item["generation"]
        }
        return .object(["entries": .array([entry]), "catalogRevision": .number(2), "revision": .number(9),
                        "schemaVersion":.number(1),"registryVersion":.number(2),"deviceID":.string(device.uuidString),"workspaceID":.string(workspace.uuidString),
                        "cached":.bool(cached), "selections":.object(["library":.object(selection)])])
    }

    @Test func requestDependsOnPairedServerSelectionAndNumericSource() throws {
        let fork = item.updating("official",.bool(false)).updating("ownerID", .number(456))
        #expect(OfficialInstallRequest.installed(fork) == nil)
        #expect(OfficialInstallRequest.installed(item.updating("source",.string("local"))) == nil)
        let install = try OfficialReview(index:index("installable"),target:target,device:device, installations:[fork],revision:9)
        #expect(install.request?["catalogEntry"] == entry)
        #expect(install.request?["installation"] == nil)
        #expect(install.request?["delivery"] == .string("registry"))
        #expect(install.request?["workspaceID"] == .string(workspace.uuidString))
        #expect(install.request?["deviceID"] == .string(device.uuidString))
        #expect(install.request?["catalogRevision"] == .number(2))
        #expect(install.request?["registryVersion"] == .number(2))
        for channel: JSON? in [nil, .number(1), .number(3)] {
            let old = try OfficialReview(index:index("installable").updating("registryVersion", channel),
                                         target:target,device:device,installations:[],revision:9)
            #expect(old.status == "incompatible" && old.request == nil)
        }
        for status in ["available","repair"] {
            let choice = try #require(OfficialInstallRequest.installed(item))
            let update = try OfficialReview(index:index(status), target:choice,device:device,installations:[fork,item],revision:9)
            #expect(update.request?["installation"] == item["id"])
            #expect(update.request?["generation"] == item["generation"])
            let wrong = try OfficialReview(index:index(status),target:choice,device:device,
                                           installations:[item.updating("repositoryID",.number(999))],revision:9)
            #expect(wrong.status == "blocked" && wrong.request == nil)
        }
    }

    @Test func offlineOrLegacyOrChangedTargetsCannotConfirm() throws {
        let offline = try OfficialReview(index:index("installable",cached:true),target:target,device:device,installations:[],revision:9)
        #expect(offline.status == "offline" && offline.request == nil)
        let missing = index("installable").updating("entries", .array([]))
        #expect(try OfficialReview(index:missing,target:target,device:device,installations:[],revision:9).status == "unlisted")
        #expect(try OfficialReview(index:missing,target:target,device:device,installations:[item],revision:9).status == "withdrawn")
        for status in ["incompatible","installed","blocked","unknown"] {
            #expect(try OfficialReview(index:index(status),target:target,device:device,installations:[item],revision:9).request == nil)
        }
        let wrong = OfficialInstallRequest(id:"library",version:"0.8.0")
        #expect(try OfficialReview(index:index("installable"),target:wrong,device:device,installations:[],revision:9).request == nil)
        for field in ["workspaceID","deviceID","catalogRevision","cached","revision","selections"] {
            #expect(throws: (any Error).self) {
                try OfficialReview(index:index("installable").updating(field,nil),target:target,device:device,installations:[],revision:9)
            }
        }
        #expect(throws:(any Error).self) {
            try OfficialReview(index:index("installable"),target:target,device:UUID(),installations:[],revision:9)
        }
    }
}

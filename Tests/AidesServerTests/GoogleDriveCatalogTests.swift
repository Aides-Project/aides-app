import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveCatalogTests {
    static func file(_ id: String, parent: String? = nil, drive: String? = nil,
                     mime: String = "text/plain", permission: Bool = true, revision: String = "1") -> CJ {
        var row: [String:CJ] = [
            "id":.string(id),"name":.string("File.txt"),"size":.string("5"),"mimeType":.string(mime),
            "trashed":.bool(false),"version":.string(revision),"isAppAuthorized":.bool(true),
            "modifiedTime":.string("2026-04-05T01:03:20.123Z"),
            "capabilities":.object(["canDownload":.bool(permission),"canListChildren":.bool(true),
                                    "canAddChildren":.bool(true)]),
            "exportLinks":.object(["application/pdf":.string("https://ignored.invalid")])
        ]
        row["parents"] = parent.map { .array([.string($0)]) }
        row["driveId"] = drive.map(CJ.string)
        return .object(row)
    }

    static func response(_ row: CJ) throws -> ServiceResponse {
        try .init(status:200,headers:["content-type":"application/json"],body:JSONEncoder().encode(row))
    }

    @Test func typedRowsProtectScopeAndContent() throws {
        for id in ["root","ROOT","A/B","../a","","ignore' or","a%20b"] {
            #expect(!GoogleDriveItem.valid(id))
        }
        let plain = Self.file("A",parent:"D")
        let item = try GoogleDriveItem(plain,scope:"personal")
        #expect(item.size == 5)
        #expect(try GoogleDriveItem(plain,scope:"school").version != item.version)
        #expect(try GoogleDriveItem(Self.file("A",parent:"D",revision:"2"),scope:"personal").version != item.version)
        for key in ["trashed","isAppAuthorized","parents","id","name"] {
            var fields = try #require(plain.objectValue)
            fields[key] = ["trashed":.bool(true),"isAppAuthorized":.bool(false),"parents":.array([.string("B"),.string("C")]),
                           "name":.string("../secret"),"id":.string("root")][key]
            #expect(throws:(any Error).self) { try GoogleDriveItem(.object(fields),scope:"test") }
        }
        #expect(throws:(any Error).self) {
            try GoogleDriveItem(Self.file("X",mime:"application/vnd.google-apps.shortcut"),scope:"test")
        }
        for (mime,permission) in [("application/vnd.google-apps.document",true),("text/plain",false)] {
            let row = try GoogleDriveItem(Self.file("X",mime:mime,permission:permission),scope:"test")
            #expect(row.size == nil && row.formats == (permission ? ["pdf"] : []))
            let ticket = try ResolvedLocationItem(row:row.row(folder:""),provider:.googledrive,folder:"",
                                                   allowed:[.preview,.read,.details,.create])
            #expect(ticket.actions == [.details])
        }
    }

    @Test func scopedPagingAndSelection() async throws {
        let catalog = GoogleDriveCatalog(scope:"bound") { path, query, _ in
            if path.last == "Folder" {
                return try Self.response(Self.file("Folder",drive:"Team",mime:GoogleDriveItem.folder))
            }
            if path.last == "First" { return try Self.response(Self.file("First",parent:"Folder",drive:"Team")) }
            #expect(path == ["drive","v3","files"])
            let pairs = Dictionary(uniqueKeysWithValues:query.map { ($0.name,$0.value ?? "") })
            #expect(pairs["q"] == "'Folder' in parents and trashed = false")
            #expect(pairs["corpora"] == "drive" && pairs["driveId"] == "Team")
            if pairs["pageToken"] == "next+" {
                return try Self.response(.object(["files":.array([
                    Self.file("Second",parent:"Folder",drive:"Team"),Self.file("Wrong",parent:"Other",drive:"Team"),
                    Self.file("Foreign",parent:"Folder",drive:"Elsewhere")
                ])]))
            }
            return try Self.response(.object(["files":.array([Self.file("First",parent:"Folder",drive:"Team")]),
                                              "nextPageToken":.string("next+")]))
        }
        let root = try await catalog.resolve(root:"Folder",folder:"")
        let list = try await catalog.children(root)
        #expect(list.partial && list.items.map(\.id) == ["First","Second"])
        #expect(try list.page(1,query:"FILE").items.map(\.id) == ["Second"])
        let stamp = try #require(list.items.first?.version)
        #expect(try await catalog.select(root:"Folder",folder:"",id:"First",version:stamp).size == 5)
        for (id,version) in [("First","old"),("Wrong",stamp),("Foreign",stamp)] {
            await #expect(throws:ComponentAdapterError.conflict) {
                try await catalog.select(root:"Folder",folder:"",id:id,version:version)
            }
        }
    }

    @Test func deniedPagesInvalidateResultsAndIncompleteListsNeverProveVacancy() async throws {
        for status in [403,429,502] {
            let catalog = GoogleDriveCatalog(scope:"view") { path, query, _ in
                if path.last == "Folder" {
                    return try Self.response(Self.file("Folder",drive:"Team",mime:GoogleDriveItem.folder))
                }
                #expect(query.contains(.init(name:"driveId",value:"Team")))
                if query.contains(.init(name:"pageToken",value:"after")) {
                    return ServiceResponse(status:status,headers:[:],body:Data())
                }
                let file = Self.file("Visible",parent:"Folder",drive:"Team")
                return try Self.response(.object(["files":.array([file]),"nextPageToken":.string("after")]))
            }
            let root = try await catalog.metadata("Folder")
            if status == 403 {
                await #expect(throws:DriveRefusal.self) { try await catalog.children(root) }
            } else {
                let listing = try await catalog.children(root)
                #expect(listing.partial && listing.items.map(\.id) == ["Visible"])
                #expect(try listing.page(0).status == "partial")
                await #expect(throws:ComponentAdapterError.unavailable) {
                    try await catalog.vacant(root:root.id,folder:"",name:"copy.txt",version:root.version)
                }
            }
        }
    }

    @Test func untrustedMetadataAndShortcutTypesCannotBecomeFiles() throws {
        for type in ["application/vnd.google-apps.shortcut","APPLICATION/VND.GOOGLE-APPS.SHORTCUT",
                     "application/vnd.google-apps.shortcut; charset=utf-8","application/vnd.google-apps.drive-sdk"] {
            #expect(throws:ComponentAdapterError.denied) {
                try GoogleDriveItem(Self.file("Alias",mime:type),scope:"view")
            }
        }
        let data = Data(#"{"id":"A","i\u0064":"B"}"#.utf8)
        let duplicate = ServiceResponse(status:200,headers:["content-type":"application/json"],body:data)
        #expect(throws:ComponentAdapterError.invalid) { try DriveRefusal.json(duplicate) }
    }

    @Test func boundedChoices() async throws {
        let catalog = GoogleDriveCatalog(scope:"owner") { _, query, _ in
            #expect(query.contains(.init(name:"q",value:"trashed = false")))
            if query.contains(.init(name:"pageToken",value:"second")) {
                return try Self.response(.object(["files":.array([Self.file("last")])]))
            }
            return try Self.response(.object(["files":.array((0..<100).map { Self.file(String($0)) }),
                                              "nextPageToken":.string("second")]))
        }
        let all = try await catalog.choices()
        #expect(try all.page(0).next == 100)
        #expect(try all.page(100).items.first?.id == "last")
        let loop = GoogleDriveCatalog(scope:"owner") { _,_,_ in
            try Self.response(.object(["files":.array([]),"nextPageToken":.string("same")]))
        }
        await #expect(throws:ServiceTransportError.pagination) { try await loop.choices() }
    }
}

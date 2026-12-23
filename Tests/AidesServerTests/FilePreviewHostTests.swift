import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FilePreviewHostTests {
    @Test func strictBoundedTablePreservesRawValues() throws {
        let csv = "001,\"a\nb\",\"1\"\"2\"\n=1+2,,"
        let table = try FilePreviewHost.table(csv,separator:",")
        #expect(table["rows"] == .array([
            .array([.string("001"),.string("a\nb"),.string("1\"2")]),
            .array([.string("=1+2"),.string(""),.string("")])
        ]))
        for csv in ["abc\"", "\"abc", "\"abc\"d"] {
            #expect(throws: ComponentAdapterError.invalid) { try FilePreviewHost.table(csv,separator:",") }
        }
        for csv in [String(repeating:"\n",count:101),String(repeating:",",count:24),String(repeating:"a",count:4097)] {
            #expect(throws: ComponentAdapterError.limit) { try FilePreviewHost.table(csv,separator:",") }
        }
    }

    @Test func diffCarriesDistinctLineNumbersAndRejectsBinaryAndBidiControls() throws {
        let diff = try FilePreviewHost.difference("a\nb\nc", "a\nc\nx", original:"old.txt")
        #expect(diff["changes"] == .array([
            .object(["op":.string("-"),"line":.int(2),"text":.string("b")]),
            .object(["op":.string("+"),"line":.int(3),"text":.string("x")])
        ]))
        #expect(throws: ComponentAdapterError.limit) {
            try FilePreviewHost.difference("",String(repeating:"\n",count:512),original:"old.txt")
        }
        #expect(try FilePreviewHost.plainText(Data("你好\r\nworld".utf8)) == "你好\nworld")
        for bytes in [Data([0xff]),Data([0]),Data("\u{202e}exe.txt".utf8)] {
            #expect(throws: ComponentAdapterError.invalid) { try FilePreviewHost.plainText(bytes) }
        }
    }
}

extension FilePreviewHostTests {
    @Test func acceptsOnlyTheTrustedStagedDescriptor() throws {
        let bytes = Data("Preview".utf8), token = Host.token()
        let file = try HostFile.stage(bytes,name:"Report.txt")
        let descriptor = file.metadata(token,digest:ComponentAdapterHost.digest(bytes))
        #expect(try FilePreviewHost.stagedDescriptor(descriptor,token:token,file:file) == descriptor)
        for key in ["name","size","kind","handle","digest","mediaType"] {
            var fields = descriptor.objectValue ?? [:]
            fields[key] = .string("changed")
            #expect(throws:ComponentAdapterError.denied) {
                try FilePreviewHost.stagedDescriptor(.object(fields),token:token,file:file)
            }
        }
    }

    @Test func pageRequiresObjectTypedResultAndRejectsNestedToken() throws {
        let contract = PackageContract(files:[:])
        let entry = CJ.object(["requires":.array([.string("connector:source")])])
        let manifest = CJ.object(["connectors":.array([.object(["id":.string("source"),"entry":.string("source.json")])])])
        func validate(_ reference:String, type:String) throws {
            let actions = CJ.array([
                .object(["id":.string("build"),"operation":.string("build")]),
                .object(["id":.string("show"),"operation":.string("show"),"input":.object(["handle":.string(reference)])])
            ])
            let page = CJ.object(["title":.string("Page"),"presentationVersion":.int(4),"actions":actions,
                "layout":.array([.object(["type":.string("button"),"action":.string("show"),"title":.string("Show")])])])
            let ops = ["build","show"].map { id -> CJ in
                let input = CJ.object(["handle":.object(["type":.string(type)])])
                let output = CJ.object(["file":.object(["type":.string("object")])])
                return .object(["id":.string(id),"availability":.array([.string("view")]),"effects":.array([.string("read")]),
                    "input":.object(["type":.string("object"),"properties":id == "show" ? input : .object([:])]),
                    "output":.object(["type":.string("object"),"properties":output])])
            }
            try contract.validatePage(page,path:"panel",entry:entry,caller:"view",
                definitions:["source.json":.object(["operations":.array(ops)])],manifest:manifest)
        }
        try validate("$result.file",type:"object")
        #expect(throws:(any Error).self) { try validate("$result.file",type:"string") }
        #expect(throws:(any Error).self) { try validate("$result.file.handle",type:"string") }
    }
}

extension FilePreviewHostTests {
    @Test func previewBudgetsAreFormatSpecific() {
        for name in ["doc.PDF","art.png","photo.Jpg","photo.jpeg"] {
            #expect(FilePreviewSupport.maximumBytes(for:name) == FormatRegistration.maxBytes)
        }
        for name in ["sheet.CSV","text.txt","日志.LOG","draft.md"] {
            #expect(FilePreviewSupport.maximumBytes(for:name) == 128 << 10)
        }
        for name in ["payload.html","note.txt.exe","unknown","binary.bin"] {
            #expect(FilePreviewSupport.maximumBytes(for:name) == nil)
        }
    }

    @Test func boundedProjectionForInlineData() async throws {
        let table = try await FilePreviewHost.project(name:"sheet.tsv",page:1,token:"inline",check:{}) { limit in
            #expect(limit == 128 << 10)
            return Data("cell\t01".utf8)
        }
        #expect(table["rows"] == .array([.array([.string("cell"),.string("01")])]))
        for (name,page) in [("unsafe.html",1),("file.txt",2),("scan.jpg",2),("unknown",1)] {
            await #expect(throws:(any Error).self) {
                try await FilePreviewHost.project(name:name,page:page,token:"inline",check:{}) { _ in
                    Issue.record("unsupported preview read its payload")
                    return Data()
                }
            }
        }
        await #expect(throws:ComponentAdapterError.denied) {
            try await FilePreviewHost.project(name:"file.txt",page:1,token:"inline",
                check:{ throw ComponentAdapterError.denied }) { _ in
                Issue.record("a revoked preview accessed bytes")
                return Data()
            }
        }
    }
}

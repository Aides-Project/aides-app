import Foundation
import Testing
@testable import AidesCore

struct FileCopyContractTests {
    @Test func explicitScopesAndLeafNames() throws {
        let source = FileLocationReference(workspace:UUID(),area:UUID(),page:UUID(),binding:UUID(),revision:"1")
        func plan(_ name: String, target: FileLocationReference? = nil) -> FileCopyPlan {
            .init(source:source, item:String(repeating:"a", count:64), target:target ?? source, name:name)
        }
        #expect(plan("测试 1.pdf").valid)
        for name in ["", ".", "..", " hi", "../A", "a/b", "/a", "x\n", "a\u{202E}txt", "a\\b"] {
            #expect(!plan(name).valid)
        }
        for target in [
            FileLocationReference(workspace:UUID(),area:source.area,page:UUID(),binding:UUID(),revision:"1"),
            FileLocationReference(workspace:source.workspace,area:UUID(),page:UUID(),binding:UUID(),revision:"1"),
            FileLocationReference(workspace:source.workspace,area:source.area,project:UUID(),page:UUID(),binding:UUID(),revision:"1")
        ] { #expect(!plan("report", target:target).valid) }
        let request = FileCopyRequest.approve(workspace:source.workspace, id:UUID(), approval:"proof")
        let bytes = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(FileCopyRequest.self,from:bytes) == request)
        #expect(!String(decoding:bytes,as:UTF8.self).contains("target"))
    }

    @Test func emptyFilesDependOnDestination() {
        for provider in FileLocationProvider.allCases {
            #expect(FileCopyPlan.accepts(bytes:0,at:provider) == (provider != .onedrive))
            #expect(FileCopyPlan.accepts(bytes:1,at:provider))
            #expect(FileCopyPlan.accepts(bytes:192 << 10,at:provider))
            #expect(!FileCopyPlan.accepts(bytes:-1,at:provider))
            #expect(!FileCopyPlan.accepts(bytes:(192 << 10) + 1,at:provider))
        }
    }

    @Test func metadataOnlyAndOversizeCannotOfferCopy() {
        func supported(_ size: Int?, _ kind: String = "file", actions: Set<FileLocationAction> = [.read]) -> Bool {
            FileCopyPlan.supports(.init(id:"id",name:"n",kind:kind,version:"1",size:size,actions:actions))
        }
        #expect(supported(0))
        #expect(supported(192 << 10))
        #expect(!supported(nil))
        #expect(!supported(-1))
        #expect(!supported((192 << 10) + 1))
        #expect(!supported(1, "package"))
        #expect(!supported(1, actions:[.preview,.details]))
    }
}

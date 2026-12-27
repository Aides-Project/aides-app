import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ArtifactFileDestinationTests {
    @Test(arguments: [".aides-edit-recovery", ".aides", ".SSH", "Credentials", ".git", "auth.json"])
    func protectedAncestorBlocksAllNativeExports(_ folder: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let parent = root.appending(path: folder).appending(path: "ordinary")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bytes = Data("sample".utf8)
        #expect(throws: ArtifactFileDestination.Failure.destination) {
            let target = try ArtifactFileDestination(parent.appending(path: "report.md"), format: .markdown)
            try target.write(bytes, expiresAt: nil)
        }
        #expect(throws: ArtifactFileDestination.Failure.destination) {
            try PlotExport.write(bytes, to: parent.appending(path: "plot.csv"))
        }
        #expect(throws: ArtifactFileDestination.Failure.destination) {
            try ChatCodeSnippet.save("sample", to: parent.appending(path: "example.swift"))
        }
        #expect(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test func previewsAndPlotsRejectAliasesAndProtectedLeavesButAllowOrdinaryFolders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let parent = root.appending(path: "Secret history")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bytes = Data("name,value\nA,1".utf8)
        let link = root.appending(path: "alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: parent)
        for url in [link.appending(path: "copy.csv"), parent.appending(path: "id_rsa.csv")] {
            #expect(throws: ArtifactFileDestination.Failure.destination) {
                try PlotExport.write(bytes, to: url)
            }
            #expect(throws: ArtifactFileDestination.Failure.destination) {
                try ArtifactFileDestination(url, format: .csv)
            }
        }
        let target = parent.appending(path: "copy.csv")
        try PlotExport.write(bytes, to: target)
        #expect(try Data(contentsOf: target) == bytes)
        #expect(try fm.contentsOfDirectory(atPath: parent.path) == ["copy.csv"])
    }
}

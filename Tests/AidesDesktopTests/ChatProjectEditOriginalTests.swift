import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct ChatProjectEditOriginalTests {
    @Test(arguments: ["", "\u{feff}第一行\r\nno newline"])
    func exclusiveVerifiedTextCopy(_ text: String) throws {
        let base = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(base) }
        let home = URL(filePath: String(cString: base)).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: "copy.txt")
        let bytes = Data(text.utf8)
        let request = ProjectEditOriginalRequest(revision: 1, file: UUID(), binding: UUID(), target: UUID())
        let run = UUID()
        let copy = ProjectEditOriginal(request: request, run: run, expires: .now.addingTimeInterval(60),
                                       digest: LocalImport.digest(bytes), bytes: bytes)
        let target = try ArtifactFileDestination(file, format: .text)
        #expect(throws: (any Error).self) { try target.writeOriginal(copy, request: request, run: UUID()) }
        let expired = ProjectEditOriginal(request: request, run: run, expires: .distantPast,
                                          digest: copy.digest, bytes: bytes)
        #expect(throws: (any Error).self) { try target.writeOriginal(expired, request: request, run: run) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try target.writeOriginal(copy, request: request, run: run)
        #expect(try Data(contentsOf: file) == bytes)
        try Data("human".utf8).write(to: file)
        #expect(throws: (any Error).self) { try target.writeOriginal(copy, request: request, run: run) }
        #expect(try Data(contentsOf: file) == Data("human".utf8))
        let privateFolder = home.appending(path: ".aides-edit-recovery")
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
        let forbidden = try ArtifactFileDestination(privateFolder.appending(path: "copy.txt"), format: .text)
        #expect(throws: (any Error).self) { try forbidden.writeOriginal(copy, request: request, run: run) }
    }
}

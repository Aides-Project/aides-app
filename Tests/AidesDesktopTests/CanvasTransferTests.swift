import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct CanvasTransferTests {
    private typealias Transfer = CanvasTransferData
    private typealias File = CanvasTransferFile
    private let frame = CanvasFrame(state: .object(["n": .number(7), "result": .number(14)]))

    private func document(_ basis: CanvasSnapshot.Basis = .example,
                          input: ComponentJSON = .object([:]), title: String = "Sample") -> CanvasDocument {
        let work = CanvasWork(title: title, purpose: "Testing", summary: "Double a number", interaction: "Drag",
                              controls: [.init(id: "n", kind: .slider, label: "Number", min: 0, max: 10)],
                              initialState: .object(["n": .number(1)]),
                              script: "if(event) state.n=event.value; state.result=state.n*2; return {state};")
        let snapshot = CanvasSnapshot(basis: basis, scope: "Test", capturedAt: .now, input: input)
        return CanvasDocument(work: work, snapshot: snapshot)
    }

    private func directory() throws -> URL {
        let base = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(base) }
        let dir = URL(filePath: String(cString: base)).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    @Test func currentStateAndPinnedRuntimeSurviveDiskRoundTrip() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "test.aidescanvas")
        let original = document()
        let package = try Transfer.package(original, frame: frame)
        try ArtifactFileDestination(url, format: .canvas).write(package, expiresAt: nil)
        let copy = try File.read(url)
        #expect(copy.work == original.work)
        #expect(copy.manifest.offlineOnly && copy.manifest.dependencies["quickjs"] != nil)
        #expect(copy.savedState == frame.state)
        #expect(try copy.invocation().state == frame.state)
        #expect(try Data(contentsOf: url) == package)
        #expect(try Transfer.csv(copy, frame: frame) == Data("\"parameter\",\"value\"\r\n\"Number\",7.0\r\n".utf8))
    }

    @Test func rejectSourceReuseRuntimeChangesAndUnsafePackages() throws {
        let linked = document(.verified)
        let withInput = document(input: .object(["rows": .array([])]))
        for doc in [linked, withInput, document(title: "Open /Users/example/Folder"), document(title: "Bearer abc123")] {
            #expect(throws: (any Error).self) { try Transfer.package(doc, frame: frame) }
            #expect(throws: (any Error).self) { try Transfer.unpack(doc.encoded()) }
        }
        let text = String(decoding: try Transfer.package(document(), frame: frame), as: UTF8.self)
        for change in [text.replacingOccurrences(of: "\"offlineOnly\":true", with: "\"offlineOnly\":false"),
                       text.replacingOccurrences(of: "\"quickjs\"", with: "\"other\""),
                       text.replacingOccurrences(of: "\"version\":1", with: "\"version\":1,\"version\":1")] {
            #expect(throws: (any Error).self) { try Transfer.unpack(Data(change.utf8)) }
        }
        #expect(throws: (any Error).self) { try Transfer.unpack(Data(count: CanvasLimits.documentBytes + 1)) }
    }

    @Test func csvUsesOnlyValidatedFilteredRows() throws {
        let a = ComponentJSON.array([.string("A"), .number(12)])
        let b = ComponentJSON.array([.string("B"), .number(24)])
        let input = ComponentJSON.object(["columns": .array([.string("category"), .string("total")]),
                                          "rows": .array([a, b])])
        let verified = document(.verified, input: input)
        func filtered(_ rows: [ComponentJSON]) -> CanvasFrame {
            .init(state: .object(["n": .number(1), "rows": .array(rows)]))
        }
        let header = "\"category\",\"total\"\r\n"
        #expect(try Transfer.csv(verified, frame: filtered([b])) == Data((header + "\"B\",24.0\r\n").utf8))
        #expect(try Transfer.csv(verified, frame: filtered([])) == Data(header.utf8))
        #expect(throws: (any Error).self) { try Transfer.csv(verified, frame: frame) }
        #expect(throws: (any Error).self) { try Transfer.csv(verified, frame: filtered([a, a])) }
        let invented = ComponentJSON.array([.string("B"), .number(25)])
        #expect(throws: (any Error).self) { try Transfer.csv(verified, frame: filtered([invented])) }
    }

    @Test func csvHandlesQuotesAndSpreadsheetFormulaPrefixes() throws {
        let state = ComponentJSON.object(["n": .number(1), "columns": .array([.string("@key"), .string("值")]),
                                           "rows": .array([.array([.string("  =\"A\",B"), .number(-1)])])])
        let csv = try Transfer.csv(document(), frame: .init(state: state))
        #expect(csv == Data("\"'@key\",\"值\"\r\n\"'  =\"\"A\"\",B\",-1.0\r\n".utf8))
    }

    @Test func refuseReplacementsSymlinksWrongFormatsAndExpiration() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appending(path: "old.csv"), alias = dir.appending(path: "alias.aidescanvas")
        let target = try ArtifactFileDestination(old, format: .csv)
        let csv = Data("label,total\nA,1".utf8)
        #expect(throws: (any Error).self) { try target.write(csv, expiresAt: .distantPast) }
        #expect(!FileManager.default.fileExists(atPath: old.path))
        let prior = Data("prior".utf8)
        try prior.write(to: old)
        #expect(throws: (any Error).self) { try target.write(csv, expiresAt: nil) }
        #expect(try Data(contentsOf: old) == prior)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: old)
        #expect(throws: (any Error).self) { try File.read(alias) }
        #expect(throws: (any Error).self) { try ArtifactFileDestination(alias, format: .canvas) }
        #expect(throws: (any Error).self) { try ArtifactFileDestination(dir.appending(path: "bad.app"), format: .csv) }
        let png = try ArtifactFileDestination(dir.appending(path: "bad.png"), format: .png)
        #expect(throws: (any Error).self) { try png.write(csv, expiresAt: nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
    }

    @Test func refuseChangedDirectoryAndIncorrectSuffix() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appending(path: "chosen")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appending(path: "notes.md")
        let selected = try ArtifactFileDestination(url, format: .markdown)
        #expect(throws: (any Error).self) { try ArtifactFileDestination(url, format: .text) }
        try FileManager.default.moveItem(at: folder, to: dir.appending(path: "moved"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try selected.write(Data("sample".utf8), expiresAt: nil) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor @Test func recheckGrantAfterCaptureAndBeforePublishing() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let doc = document()
        let bytes = try doc.encoded(validators: .standard)
        let access = ArtifactAccess(workspaceID: UUID(), areaID: nil, chatID: UUID(), messageID: UUID(),
                                    reference: .init(id: UUID(), revision: 1), purpose: .export)
        let descriptor = ArtifactDescriptor(access: access, format: .canvas, byteCount: bytes.count,
                                            sha256: ArtifactFormat.digest(bytes), expiresAt: nil)
        let granted = try #require(descriptor.verified(bytes, for: access))
        let target = dir.appending(path: "image.png")
        let destination = try ArtifactFileDestination(target, format: .png)
        var captured = false
        var reads = [ArtifactPurpose]()
        do {
            try await File.export(.png, to: destination, document: doc, frame: frame, authorize: { purpose in
                reads.append(purpose)
                guard !captured else { throw Transfer.Failure.restricted }
                return granted
            }, png: {
                captured = true
                return Data([1])
            }, lease: { nil })
            Issue.record("Published after the source was revoked")
        } catch Transfer.Failure.restricted { }
        #expect(reads == [.export, .export] && captured)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        let copy = dir.appending(path: "example.aidescanvas")
        let package = try ArtifactFileDestination(copy, format: .canvas)
        try await File.export(.package, to: package, document: doc, frame: frame,
                              authorize: { _ in granted }, png: { throw Transfer.Failure.invalid }, lease: { nil })
        #expect(try File.read(copy).savedState == frame.state)
    }
}

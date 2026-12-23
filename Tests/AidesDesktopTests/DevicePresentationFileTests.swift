import AidesCore
import AppKit
import Foundation
import Testing
@testable import AidesDesktop

struct DevicePresentationFileTests {
    @Test func binaryImagesAndScriptHeadersDoNotBecomeDocuments() throws {
        for bad in [Data("#!/bin/sh".utf8), Data(" \n#!/usr/bin/env".utf8), Data([0xcf,0xfa,0xed,0xfe]),
                    Data([0xfe,0xed,0xfa,0xce]), Data([0xca,0xfe,0xba,0xbe]), Data([0x7f,0x45,0x4c,0x46])] {
            for format in [DevicePresentationFormat.text, .pdf, .png, .jpeg, .grapher] {
                #expect(throws: AppleFailure.unauthorized) { try DevicePresentationFile(format: format, data: bad) }
            }
        }
        for format in [DevicePresentationFormat.pdf, .png, .jpeg] {
            #expect(throws: AppleFailure.invalid) { try DevicePresentationFile(format: format, data: Data("fake".utf8)) }
        }
        let words = Data("Demo · 示例".utf8)
        #expect(try DevicePresentationFile(format: .text, data: words).data == words)
        #expect(throws: AppleFailure.invalid) { try DevicePresentationFile(format: .text, data: Data([0])) }
        #expect(throws: AppleFailure.tooLarge) {
            try DevicePresentationFile(format: .text, data: Data(repeating: 65, count: (2 << 20) + 1))
        }
    }

    @Test func neverFollowsAnUnknownDefaultOrAGrapherImpostor() async throws {
        #expect(throws: AppleFailure.unavailable) { try DevicePresentationApp.checked(nil, format: .text) }
        let fake = URL(filePath: "/private/tmp/\(UUID().uuidString)/Grapher.app")
        #expect(throws: AppleFailure.unsupported) { try DevicePresentationApp.checked(fake, format: .grapher) }
        if let text = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            #expect(try DevicePresentationApp.checked(text, format: .text).identifier == "com.apple.TextEdit")
            #expect(throws: AppleFailure.unauthorized) { try DevicePresentationApp.checked(text, format: .grapher) }
        }
        if let graph = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.grapher") {
            #expect(await DevicePresentationApp.hasGrapher())
            #expect(try DevicePresentationApp.checked(graph, format: .grapher).identifier == "com.apple.grapher")
        } else {
            #expect(await !DevicePresentationApp.hasGrapher())
        }
    }

    @Test func intentAndRevisionCheckedBeforeAnyPresentation() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path: "Sample.txt")
        try Data("sample".utf8).write(to: file)
        let chain = try AppleFileChain(root: sample.root, protected: []).child(file.lastPathComponent)
        let root = AppleFileRoot(chain: chain,
            grant: .init(binding: sample.binding, generation: sample.generation, resource: UUID(), profile: "apple.files"),
            location: .local, validate: { try $0.validate(protected: []) })
        let first = try DeviceFileCoordinator.metadata(file)
        let copy = try await DevicePresentationFile.prepare(root, metadata: first, action: .preview, expires: .distantFuture)
        #expect(copy.data == Data("sample".utf8))
        await #expect(throws: AppleFailure.unsupported) {
            try await DevicePresentationFile.prepare(root, metadata: first, action: .grapher, expires: .distantFuture)
        }
        await #expect(throws: AppleFailure.timeout) {
            try await DevicePresentationFile.prepare(root, metadata: first, action: .open, expires: .distantPast)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        let changed = try DeviceFileCoordinator.metadata(file)
        await #expect(throws: AppleFailure.conflict) {
            try await DevicePresentationFile.verify(root, metadata: first, content: true)
        }
        await #expect(throws: AppleFailure.unauthorized) {
            try await DevicePresentationFile.prepare(root, metadata: changed, action: .open, expires: .distantFuture)
        }
        try await DevicePresentationFile.verify(root, metadata: changed, content: false)
        try FileManager.default.moveItem(at: file, to: sample.root.appending(path: "Moved.txt"))
        try Data("sample".utf8).write(to: file)
        await #expect(throws: AppleFailure.conflict) {
            try await DevicePresentationFile.verify(root, metadata: changed, content: false)
        }
    }
}

extension DevicePresentationFileTests {
    @Test func transientPreviewCopyIsPrivateAndNeverDeletesAReplacement() throws {
        let payload = try DevicePresentationFile(format: .text, data: Data("Synthetic".utf8))
        let preview = try DevicePreviewCopy(payload)
        let folder = preview.url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let permissions = try FileManager.default.attributesOfItem(atPath: preview.url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o400)
        #expect(try Data(contentsOf: preview.url) == payload.data)
        try preview.remove()
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        let next = try DevicePreviewCopy(payload)
        defer { try? FileManager.default.removeItem(at: next.url.deletingLastPathComponent()) }
        try FileManager.default.removeItem(at: next.url)
        let unrelated = Data("Unrelated".utf8)
        try unrelated.write(to: next.url)
        #expect(throws: (any Error).self) { try next.remove() }
        #expect(try Data(contentsOf: next.url) == unrelated)
    }
}

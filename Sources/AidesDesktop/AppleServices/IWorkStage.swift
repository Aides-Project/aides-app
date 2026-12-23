import AidesCore
import CryptoKit
import Foundation
import Synchronization

private final class IWorkReceipt: Sendable {
    struct State {
        var active = true
        var digest: SHA256.Digest?
        var publishing = false
        var published = false
    }
    let state = Mutex(State())

    func pin(_ data: Data, initial: Bool) throws {
        let actual = SHA256.hash(data: data)
        try state.withLock { state in
            guard state.active, !state.publishing else { throw AppleFailure.revoked }
            if let digest = state.digest {
                guard digest == actual else { throw AppleFailure.conflict }
            } else {
                guard initial else { throw AppleFailure.unauthorized }
                state.digest = actual
            }
        }
    }
}

struct IWorkStage: Sendable {
    let document: URL?
    let image: URL?
    let output: URL?
    let files: [AutomationFile]
    let version: String
    private let scratch: IWorkScratch
    private let request: AppleServiceRequest
    private let target: AutomationTarget
    private let name: String?
    private let folder: URL?
    private let folderState: DeviceFileMetadata?
    private let suffix: String
    private let receipt: IWorkReceipt
    private let validate: @Sendable () async throws -> Void

    init(_ request: AppleServiceRequest, target: AutomationTarget, name: String?, choice: IWorkChoice,
         record: IWorkBookmark, scratch: IWorkScratch, validate: @escaping @Sendable () async throws -> Void) throws {
        guard let ext = target.nativeExtension else { throw AppleFailure.invalid }
        self.request = request
        self.target = target
        self.name = name
        self.scratch = scratch
        self.validate = validate
        self.folder = choice.folder
        version = record.version
        document = choice.document == nil ? nil : scratch.file("Input." + ext)
        image = choice.image == nil ? nil : scratch.file("Insertion.png")
        var files = [AutomationFile]()
        if let document { files.append(.document(document)) }
        if let image { files.append(.image(image)) }
        let receipt = IWorkReceipt()
        self.receipt = receipt
        if let name, let folder = choice.folder {
            let suffix = try Self.suffix(name, target: target, operation: request.invocation.operation)
            self.suffix = suffix
            folderState = try DeviceFileCoordinator.metadata(folder, iCloud: record.folder?.cloud == true)
            let url = scratch.file(suffix == "zip" ? "Images" : "Output." + suffix)
            output = url
            files.append(.output(url))
            if suffix == ext {
                files.append(.verification(url, AutomationVerification { data in
                    try IWorkFormat.native(data, target: target)
                    try receipt.pin(data, initial: true)
                }))
            }
            do {
                try ChatAttachmentFiles.withDirectory(in: folder) { parent in
                    typealias Disk = ComponentFileDisk<DeviceDiskFailure>
                    if suffix == "key" { try Disk.vacant(KeynoteDestination(name), in: parent) }
                    else { try Disk.vacant(name, in: parent) }
                }
            } catch { throw AppleFailure.conflict }
        } else {
            output = nil
            folderState = nil
            suffix = ""
        }
        self.files = files
    }

    private static func suffix(_ name: String, target: AutomationTarget, operation: String) throws -> String {
        let suffix = (name as NSString).pathExtension.lowercased()
        guard FileAction.leaf(name), name.utf8.count <= 160 else { throw AppleFailure.invalid }
        if operation == "export" {
            let formats: [AutomationTarget: Set<String>] = [.pages: ["docx", "epub", "pdf"],
                .numbers: ["xlsx", "csv", "pdf"], .keynote: ["pptx", "zip", "pdf"]]
            guard formats[target]?.contains(suffix) == true else { throw AppleFailure.invalid }
        } else if suffix != target.nativeExtension { throw AppleFailure.invalid }
        if suffix == "key" { _ = try KeynoteDestination(name) }
        else { try ComponentFilePin.validate(name) }
        return suffix
    }

    func check() async throws {
        guard receipt.state.withLock({ $0.active }) else { throw AppleFailure.revoked }
        try await validate()
        try scratch.check()
        guard receipt.state.withLock({ $0.active }) else { throw AppleFailure.revoked }
    }

    /// Only the approved Numbers rectangle is encoded by the trusted adapter.
    func writeCSV(_ data: Data) async throws {
        guard target == .numbers, suffix == "csv", let output else { throw AppleFailure.unauthorized }
        try await check()
        try IWorkFormat.exported(data, suffix: suffix)
        try scratch.write(data, to: output)
        try receipt.pin(data, initial: true)
        try await check()
    }

    private func read() async throws -> (Data, Int) {
        guard let output else { throw AppleFailure.unauthorized }
        try await check()
        let result = try scratch.output(output, suffix: suffix, target: target)
        try receipt.pin(result.0, initial: suffix != target.nativeExtension && suffix != "csv")
        try await check()
        return result
    }

    func readOutput() async throws -> Data { try await read().0 }
    func exportCount() async throws -> Int { try await read().1 }

    func publish() async throws -> DeviceFileMetadata {
        guard let folder, let folderState, let name else { throw AppleFailure.unauthorized }
        let data = try await readOutput()
        try receipt.state.withLock {
            guard $0.active, !$0.publishing else { throw AppleFailure.conflict }
            $0.publishing = true
        }
        let coordinator = DeviceFileCoordinator(iCloud: folderState.isUbiquitous, expires: request.expires) {
            try await check()
        }
        let result: DeviceFileMetadata
        if suffix == "key" {
            result = try await coordinator.saveKeynote(data, to: folder, revision: folderState.revision, name: name)
        } else {
            result = try await coordinator.saveCopy(data, to: folder, revision: folderState.revision, name: name)
        }
        receipt.state.withLock { $0.published = true }
        return result
    }

    var published: Bool { receipt.state.withLock { $0.published } }
    func finish() { receipt.state.withLock { $0.active = false } }
}

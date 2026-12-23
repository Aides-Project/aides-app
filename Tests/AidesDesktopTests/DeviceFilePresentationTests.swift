import AidesCore
import AppKit
import PDFKit
import QuickLookUI
import Testing
@testable import AidesDesktop

@MainActor
struct DeviceFilePresentationTests {
    private let helper = AppleFilesAdapterTests()

    private func setup(_ sample: FileDeviceSample, _ name: String, presenter: DevicePresentation)
        async throws -> ((AppleFilesAdapter, String), ComponentJSON) {
        try sample.setup()
        let file = sample.root.appending(path: name)
        try Data("Synthetic".utf8).write(to: file)
        let roots = AppleFileRoots(vault: sample.vault()) { _ in .init(url: file, syncFolder: false) }
        roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        let adapter = AppleFilesAdapter(roots: roots, presenter: presenter)
        let actions = await adapter.status().operations
        let grant = try await adapter.selectSource(sample.request(actions: actions))
        let installed = (adapter, grant.resourceID)
        let rows = try await helper.invoke(sample, installed, "browse", helper.listing())
        let reference = try helper.reference(#require(rows["items"]?.arrayValue?.first))
        return (installed, reference)
    }

    @Test func onlyFinderSelectionReceivesRevealAndNoContentOrLocationReturns() async throws {
        let sample = FileDeviceSample()
        defer { sample.cleanup() }
        let presenter = DevicePresentation()
        var selected = [String]()
        presenter.session = { .interactive }
        presenter.resolve = { _, _ in throw AppleFailure.unavailable }
        presenter.open = { _, _ in Issue.record("Must not open an app") }
        presenter.reveal = { selected.append($0.lastPathComponent) }
        let (installed, reference) = try await setup(sample, "Demo.command", presenter: presenter)
        #expect(try await helper.invoke(sample, installed, "reveal", reference) == .object(["status": .string("ok")]))
        #expect(selected == ["Demo.command"])
        for action in ["open", "preview", "grapher"] {
            await #expect(throws: AppleFailure.unsupported) {
                try await helper.invoke(sample, installed, action, reference)
            }
        }
        presenter.session = { .headless }
        await #expect(throws: AppleFailure.headless) {
            try await helper.invoke(sample, installed, "reveal", reference)
        }
        presenter.session = { .locked }
        await #expect(throws: AppleFailure.locked) {
            try await helper.invoke(sample, installed, "reveal", reference)
        }
        #expect(selected == ["Demo.command"])
    }

    @Test func beforeAndAfterHandoffChecksBracketOneAuthorizedOpen() async throws {
        let sample = FileDeviceSample()
        defer { sample.cleanup() }
        let presenter = DevicePresentation()
        presenter.session = { .interactive }
        presenter.resolve = { _, _ in throw AppleFailure.unavailable }
        var names = [String]()
        presenter.open = { _, file in names.append(file.lastPathComponent) }
        let (installed, reference) = try await setup(sample, "Report.txt", presenter: presenter)
        await #expect(throws: AppleFailure.unavailable) {
            try await helper.invoke(sample, installed, "open", reference)
        }
        #expect(names.isEmpty)
        presenter.resolve = { file, format in
            guard format == .text else { throw AppleFailure.invalid }
            return .init(url: file.deletingLastPathComponent(), identifier: "sample")
        }
        let receipt = try await helper.invoke(sample, installed, "open", reference)
        #expect(receipt == .object(["status": .string("ok")]))
        #expect(names == ["Report.txt"])
        presenter.open = { _, file in
            names.append(file.lastPathComponent)
            try Data("Changed after dispatch".utf8).write(to: file)
        }
        await #expect(throws: AppleFailure.unknown) {
            try await helper.invoke(sample, installed, "open", reference)
        }
        await #expect(throws: AppleFailure.conflict) {
            try await helper.invoke(sample, installed, "open", reference)
        }
        #expect(names.count == 2)
        installed.0.disconnect()
        await #expect(throws: AppleFailure.revoked) {
            try await helper.invoke(sample, installed, "reveal", reference)
        }
    }

    @Test func candidateChangedWhileResolvingDefaultApplication() async throws {
        let sample = FileDeviceSample()
        defer { sample.cleanup() }
        let presenter = DevicePresentation()
        presenter.session = { .interactive }
        presenter.resolve = { file, _ in
            try Data("Changed before dispatch".utf8).write(to: file)
            return .init(url: file.deletingLastPathComponent(), identifier: "sample")
        }
        presenter.open = { _, _ in Issue.record("Substituted file reached handler") }
        let (installed, reference) = try await setup(sample, "Report.txt", presenter: presenter)
        await #expect(throws: AppleFailure.conflict) {
            try await helper.invoke(sample, installed, "open", reference)
        }
    }
}

extension DeviceFilePresentationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FILES_PREVIEW_NATIVE"] == "1"),
          arguments: ["close", "revoke", "stop", "lock", "cancel"])
    func quickLookClosesAndRemovesItsSnapshot(_ method: String) async throws {
        _ = NSApplication.shared
        let sample = FileDeviceSample()
        defer { sample.cleanup() }
        let presenter = DevicePresentation()
        presenter.session = { .interactive }
        let (installed, reference) = try await setup(sample, "Test.txt", presenter: presenter)
        let grant = try #require(UUID(uuidString: installed.1))
        var copy: URL?
        presenter.preview.display = { panel in
            // Keep the real Quick Look view offscreen. Never activate the
            // desktop or ask the system to open a file during the test.
            guard let ql = panel.contentView as? QLPreviewView else { return false }
            copy = ql.previewItem.previewItemURL
            return true
        }
        let task = Task { try await helper.invoke(sample, installed, "preview", reference) }
        defer { task.cancel(); presenter.preview.dismiss() }
        for _ in 0..<200 {
            if copy != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let url = try #require(copy)
        #expect(try Data(contentsOf: url) == Data("Synthetic".utf8))
        #expect(!url.path.hasPrefix(sample.root.path))
        NotificationCenter.default.post(name: AppleFileRoots.didRevoke, object: UUID())
        #expect(presenter.preview.window != nil)
        switch method {
        case "stop": installed.0.disconnect()
        case "revoke": NotificationCenter.default.post(name: AppleFileRoots.didRevoke, object: grant)
        case "close": presenter.preview.window?.cancelOperation(nil)
        case "lock": presenter.session = { .locked }
        default: task.cancel()
        }
        if method == "close" {
            #expect(try await task.value["status"] == .string("ok"))
        } else {
            await #expect(throws: AppleFailure.partial) { try await task.value }
        }
        #expect(presenter.preview.window == nil)
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: sample.root.appending(path: "Test.txt")) == Data("Synthetic".utf8))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FILES_PREVIEW_NATIVE"] == "1"))
    func nativePDFUsesNoTemporaryURL() async throws {
        _ = NSApplication.shared
        let bytes = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 450, height: 250)
        let sink = try #require(CGDataConsumer(data: bytes))
        let pdf = try #require(CGContext(consumer: sink, mediaBox: &box, nil))
        pdf.beginPDFPage(nil)
        pdf.fill(CGRect(x: 20, y: 20, width: 10, height: 10))
        pdf.endPDFPage()
        pdf.closePDF()
        let source = try DevicePresentationFile(format: .pdf, data: bytes as Data)
        let panel = DevicePreviewPanel()
        var pages: Int?
        panel.display = { window in
            let document = (window.contentView as? PDFView)?.document
            #expect(document?.documentURL == nil)
            pages = document?.pageCount
            window.close()
            return true
        }
        try await panel.show(source, name: "Demo.pdf", grant: UUID(), expires: .now.addingTimeInterval(20)) {}
        #expect(pages == 1)
        #expect(panel.window == nil)
    }
}

extension DeviceFilePresentationTests {
    @Test func grapherIsNeverARegularOpen() async throws {
        let sample = FileDeviceSample()
        defer { sample.cleanup() }
        let presenter = DevicePresentation()
        var sent = 0
        presenter.session = { .interactive }
        presenter.resolve = { file, format in
            guard format == .grapher else { throw AppleFailure.invalid }
            return .init(url: file.deletingLastPathComponent(), identifier: "synthetic-grapher")
        }
        presenter.open = { app, file in
            #expect(app.identifier == "synthetic-grapher" && file.lastPathComponent == "Example.gcx")
            sent += 1
        }
        let (installed, reference) = try await setup(sample, "Example.gcx", presenter: presenter)
        await #expect(throws: AppleFailure.unsupported) {
            try await helper.invoke(sample, installed, "open", reference)
        }
        #expect(sent == 0)
        if await installed.0.status().operations.contains("grapher") {
            let receipt = try await helper.invoke(sample, installed, "grapher", reference)
            #expect(receipt == .object(["status": .string("ok")]))
            #expect(sent == 1)
        } else {
            await #expect(throws: AppleFailure.revoked) {
                try await helper.invoke(sample, installed, "grapher", reference)
            }
        }
    }
}

extension DeviceFilePresentationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_FILES_PREVIEW_NATIVE"] == "1"))
    func cancelledLeaseClosesQuickLookEvenDuringBlockedValidation() async throws {
        _ = NSApplication.shared
        let panel = DevicePreviewPanel()
        panel.display = { _ in true }
        let source = try DevicePresentationFile(format: .text, data: Data("Synthetic".utf8))
        var pending: CheckedContinuation<Void, Never>?
        let task = Task {
            try await panel.show(source, name: "Test.txt", grant: UUID(), expires: .now.addingTimeInterval(30)) {
                if panel.window != nil { await withCheckedContinuation { pending = $0 } }
            }
        }
        defer { task.cancel(); pending?.resume(); panel.dismiss() }
        for _ in 0..<200 where pending == nil { try await Task.sleep(for: .milliseconds(10)) }
        let check = try #require(pending)
        let url = try #require((panel.window?.contentView as? QLPreviewView)?.previewItem.previewItemURL)
        task.cancel()
        for _ in 0..<100 where panel.window != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(panel.window == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        pending = nil
        check.resume()
        await #expect(throws: AppleFailure.partial) { try await task.value }
    }
}

extension DeviceFilePresentationTests {
    @Test(arguments: ["before", "after", "unrelated"])
    func localGrantWithdrawalDuringHandoff(_ when: String) async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path: "Synthetic.txt")
        try Data("Selected".utf8).write(to: file)
        let vault = sample.vault()
        let roots = AppleFileRoots(vault: vault) { _ in .init(url: sample.root, syncFolder: false) }
        roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        let presenter = DevicePresentation()
        presenter.session = { .interactive }
        let adapter = AppleFilesAdapter(roots: roots, presenter: presenter)
        let grant = try await adapter.selectSource(sample.request(actions: ["browse", "open"]))
        _ = try await adapter.selectSource(sample.request(actions: ["browse"]))
        let confirmed = try await vault.index(sample.device).map(\.grant)
        await roots.reconcile { .init(workspaceID: sample.workspace, grants: confirmed) }
        let installed = (adapter, grant.resourceID)
        let listing = try await helper.invoke(sample, installed, "browse", helper.listing())
        let reference = try helper.reference(#require(listing["items"]?.arrayValue?.first))
        @MainActor @Sendable func withdraw() async {
            let live = confirmed.filter { ($0.resource.uuidString == grant.resourceID) == (when == "unrelated") }
            await roots.reconcile { .init(workspaceID: sample.workspace, grants: live) }
        }
        presenter.resolve = { url, _ in
            if when != "after" { await withdraw() }
            return .init(url: url.deletingLastPathComponent(), identifier: "fixture")
        }
        var opens = 0
        presenter.open = { _, url in
            #expect(url.path == file.path)
            opens += 1
            if when == "after" { await withdraw() }
        }
        if when == "unrelated" {
            #expect(try await helper.invoke(sample, installed, "open", reference)["status"] == .string("ok"))
        } else {
            await #expect(throws: when == "before" ? AppleFailure.revoked : AppleFailure.unknown) {
                try await helper.invoke(sample, installed, "open", reference)
            }
            await #expect(throws: AppleFailure.revoked) {
                try await helper.invoke(sample, installed, "open", reference)
            }
        }
        #expect(opens == (when == "before" ? 0 : 1))
        #expect(try Data(contentsOf: file) == Data("Selected".utf8))
    }

    @Test(.enabled(if: ["locked", "headless"].contains(ProcessInfo.processInfo.environment["AIDES_APPLE_EXPECT_SESSION"] ?? "")))
    func realInactiveDesktopRejectsFileHandoffs() async throws {
        let sample = FileDeviceSample()
        defer { sample.cleanup() }
        let presenter = DevicePresentation()
        presenter.resolve = { _, _ in throw AppleFailure.invalid }
        presenter.open = { _, _ in Issue.record("Unexpected app request") }
        presenter.reveal = { _ in Issue.record("Unexpected Finder request") }
        presenter.preview.display = { _ in Issue.record("Unexpected preview"); return false }
        let (installed, reference) = try await setup(sample, "Synthetic.txt", presenter: presenter)
        let expected = ProcessInfo.processInfo.environment["AIDES_APPLE_EXPECT_SESSION"] == "locked"
            ? AppleFailure.locked : AppleFailure.headless
        for operation in ["open", "reveal", "preview"] {
            await #expect(throws: expected) {
                try await helper.invoke(sample, installed, operation, reference)
            }
        }
        #expect(presenter.preview.window == nil)
    }
}

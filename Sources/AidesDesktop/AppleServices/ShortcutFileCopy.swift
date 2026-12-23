import AidesCore
import Darwin
import Foundation

/// The panel supplies one local .txt. No original name, sibling or original
/// URL is supplied to Shortcuts. Never modify or remove the selected file.
struct ShortcutFileCopy: Sendable {
    let url: URL

    /// Capture identity in the panel callback, before yielding for an online
    /// lease check. Do not read the file or materialize a placeholder here.
    static func capture(_ selected: URL) throws -> ComponentFilePin {
        guard selected.host(percentEncoded: false)?.isEmpty != false, selected.baseURL == nil,
              !selected.path.contains("\0"), !selected.pathComponents.contains("."),
              !selected.pathComponents.contains("..") else { throw AppleFailure.invalid }
        guard selected.isFileURL, selected.pathExtension.lowercased() == "txt" else { throw AppleFailure.invalid }
        return try DeviceFileSnapshot.withoutHydration {
            guard (try? selected.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
            else { throw AppleFailure.invalid }
            guard let pin = try? ComponentFilePin.choose(selected, directory: false) else { throw AppleFailure.unauthorized }
            guard pin.size <= ShortcutScope.fileLimit else { throw AppleFailure.tooLarge }
            guard pin.size > 0 else { throw AppleFailure.invalid }
            return pin
        }
    }

    static func pin(_ selected: URL) throws -> ComponentFilePin {
        try validate(capture(selected))
    }

    private static func validate(_ pin: ComponentFilePin) throws -> ComponentFilePin {
        guard let name = pin.name else { throw AppleFailure.invalid }
        let selected = pin.root.appendingPathComponent(name)
        let snapshot = try DeviceFileSnapshot.inspect(selected, iCloud: false)
        guard snapshot.metadata.isLocal, !snapshot.metadata.isDirectory, !snapshot.metadata.isPackage,
              snapshot.metadata.state != .conflict, snapshot.metadata.state != .error else { throw AppleFailure.unauthorized }
        guard (try? capture(selected)) == pin else { throw AppleFailure.conflict }
        return pin
    }

    @concurrent static func confirm(_ selection: ComponentFilePin, check: ShortcutCheck) async throws -> ComponentFilePin {
        try Task.checkCancellation()
        try await check()
        try Task.checkCancellation()
        return try validate(selection)
    }

    init(_ pin: ComponentFilePin) throws {
        let data = try DeviceFileSnapshot.withoutHydration {
            guard let bytes = try? pin.chunk(0..<pin.size) else { throw AppleFailure.conflict }
            guard let text = String(data: bytes, encoding: .utf8), ShortcutScope.validText(text)
            else { throw AppleFailure.invalid }
            return bytes
        }
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw AppleFailure.unavailable }
        url = directory.appendingPathComponent("Input.txt")
        let fd = (try? ChatAttachmentFiles.withDirectory(in: directory) {
            openat($0, "Input.txt", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }) ?? -1
        guard fd >= 0 else { rmdir(directory.path); throw AppleFailure.unavailable }
        do {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
        } catch {
            remove()
            throw AppleFailure.unavailable
        }
    }

    func remove() {
        let directory = url.deletingLastPathComponent()
        try? ChatAttachmentFiles.withDirectory(in: directory) { fd in
            _ = unlinkat(fd, "Input.txt", 0)
        }
        rmdir(directory.path)
    }
}

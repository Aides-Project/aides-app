import AidesCore
import Darwin
import Foundation

/// The panel supplies one local .txt. No original name, sibling or original
/// URL is supplied to Shortcuts. Never modify or remove the selected file.
struct ShortcutFileCopy: Sendable {
    let url: URL

    init(_ selected: URL) throws {
        guard selected.isFileURL, selected.pathExtension.lowercased() == "txt",
              (try? selected.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        else { throw AppleFailure.invalid }
        let name = selected.lastPathComponent
        let data: Data
        do {
            try ChatAttachmentFiles.validate(name: name)
            data = try ChatAttachmentFiles.withDirectory(in: selected.deletingLastPathComponent()) { directory in
                let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw AppleFailure.unauthorized }
                let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? input.close() }
                var before = stat()
                guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
                      before.st_flags & UInt32(SF_DATALESS) == 0 else { throw AppleFailure.unauthorized }
                guard before.st_size <= ShortcutScope.fileLimit else { throw AppleFailure.tooLarge }
                guard let bytes = try input.read(upToCount: ShortcutScope.fileLimit + 1), !bytes.isEmpty,
                      bytes.count == before.st_size, let text = String(data: bytes, encoding: .utf8),
                      ShortcutScope.validText(text) else { throw AppleFailure.invalid }
                var after = stat()
                guard fstat(fd, &after) == 0, after.st_size == before.st_size, after.st_nlink == 1,
                      after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
                      after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw AppleFailure.conflict }
                return bytes
            }
        } catch let failure as AppleFailure { throw failure }
        catch { throw AppleFailure.unauthorized }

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

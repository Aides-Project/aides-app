import AidesCore
import Darwin
import Foundation

/// Quick Look receives neither the selected URL nor its directory. The only
/// allowed representations are verified UTF-8 and normalized PNG. PDFKit
/// displays the PDF snapshot from memory, with no file URL.
struct DevicePreviewCopy: Sendable {
    private let directory: ComponentFilePin
    private let file: ComponentFilePin
    let url: URL

    init(_ snapshot: DevicePresentationFile) throws {
        let name: String
        switch snapshot.format {
        case .text: name = "Preview.txt"
        case .png, .jpeg: name = "Preview.png"
        case .pdf, .grapher: throw AppleFailure.unsupported
        }
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(component: UUID().uuidString, directoryHint: .isDirectory)
        guard mkdir(root.path, 0o700) == 0 else { throw AppleFailure.unavailable }
        do {
            let folder = try ComponentFilePin.choose(root, directory: true)
            file = try folder.withParent { parent in
                let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw AppleFailure.unavailable }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                do {
                    try handle.write(contentsOf: snapshot.data)
                    guard fchmod(fd, 0o400) == 0 else { throw AppleFailure.unavailable }
                    let pinned = try folder.child(name, at: parent)
                    guard pinned.size == snapshot.data.count else { throw AppleFailure.conflict }
                    return pinned
                } catch {
                    _ = unlinkat(parent, name, 0)
                    throw error
                }
            }
            directory = folder
            url = root.appending(component: name, directoryHint: .notDirectory)
        } catch {
            _ = rmdir(root.path)
            throw AppleFailure.unavailable
        }
    }

    func remove() throws {
        try directory.withParent { parent in
            let current = try directory.child(url.lastPathComponent, at: parent)
            guard current.version == file.version, unlinkat(parent, url.lastPathComponent, 0) == 0,
                  rmdir(directory.root.path) == 0 else { throw AppleFailure.partial }
        }
    }
}

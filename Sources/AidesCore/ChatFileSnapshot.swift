import Foundation
import PDFKit

public enum ChatFileSnapshot {
    static func checked(_ url: URL) throws -> URLResourceValues {
        let path = url.path
        let components = url.pathComponents
        let comparablePath = path.precomposedStringWithCanonicalMapping.lowercased()
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
            .precomposedStringWithCanonicalMapping.lowercased()
        let protectedRoots = [home + "/library/application support/aides", home + "/library/keychains"]
        guard url.isFileURL, path.hasPrefix("/"), path.utf8.count <= 4_096, components.count <= 64,
              comparablePath != home, !home.hasPrefix(comparablePath.hasSuffix("/") ? comparablePath : comparablePath + "/"),
              !components.contains(where: ChatAttachmentFiles.isProtectedComponent),
              !protectedRoots.contains(where: { comparablePath == $0 || comparablePath.hasPrefix($0 + "/") }),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ChatAttachmentError.invalid
        }
        let attributes = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey])
        guard attributes.isSymbolicLink != true, attributes.isAliasFile != true else { throw ChatAttachmentError.invalid }
        return attributes
    }

    static func data(_ url: URL, limit: Int) throws -> Data {
        guard try checked(url).isRegularFile == true else { throw ChatAttachmentError.invalid }
        return try ChatAttachmentFiles.read(url.lastPathComponent, in: url.deletingLastPathComponent(), maximumBytes: limit)
    }

    public static func read(_ url: URL) throws -> ChatFileAttachment {
        let attributes = try checked(url)
        let name = url.lastPathComponent
        let attachment: ChatFileAttachment
        if attributes.isDirectory == true {
            let entries = try ChatAttachmentFiles.list(in: url)
            let limit = ChatFileAttachment.maximumFolderEntries
            attachment = ChatFileAttachment(name: name, entries: Array(entries.prefix(limit)), truncated: entries.count > limit)
        } else if attributes.isRegularFile == true {
            let isImage = ChatImageSnapshot.supports(url)
            let limit = isImage ? ChatImageSnapshot.maximumSourceBytes : ChatFileAttachment.maximumFileBytes
            let bytes: Data
            do {
                bytes = try ChatAttachmentFiles.read(name, in: url.deletingLastPathComponent(), maximumBytes: limit)
            } catch ChatAttachmentFileError.tooLarge {
                if url.pathExtension.lowercased() == "pdf" { throw StorageError("Import large PDFs through a library.") }
                throw isImage ? ChatAttachmentError.image : ChatAttachmentError.text
            }
            if isImage {
                attachment = ChatFileAttachment(name: name, image: try ChatImageSnapshot.make(from: bytes))
            } else if url.pathExtension.lowercased() == "pdf" {
                let safety = PDFFormatSafety()
                guard let pdf = try? safety.open(bytes), !pdf.isEncrypted, !pdf.isLocked, pdf.allowsCopying,
                      (1...100).contains(pdf.pageCount) else {
                    throw StorageError("Unreadable or oversized PDF.")
                }
                var extracted = "PDF text layer only. Figures and scanned content have not been read.\n"
                for page in 0..<pdf.pageCount {
                    guard let source = pdf.page(at: page), (try? safety.check(source)) != nil,
                          source.numberOfCharacters <= 32_768, let text = source.string,
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw StorageError("No readable text. Scanned pages need text recognition.")
                    }
                    extracted += "Page \(page + 1) · PDF text layer\n" + text + "\n"
                    guard extracted.utf8.count <= ChatFileAttachment.maximumFileBytes else {
                        throw StorageError("Import large PDFs through a library.")
                    }
                }
                attachment = ChatFileAttachment(name: name, text: extracted)
            } else {
                guard let text = String(data: bytes, encoding: .utf8) else { throw ChatAttachmentError.text }
                attachment = ChatFileAttachment(name: name, text: text)
            }
        } else {
            throw ChatAttachmentError.invalid
        }
        try ChatFileAttachment.validate([attachment])
        return attachment
    }
}

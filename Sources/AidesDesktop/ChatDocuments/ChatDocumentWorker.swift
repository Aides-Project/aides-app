import AidesCore
import Darwin
import Foundation

/// This Mac's bundled, read-only document inspectors. Never pass them the
/// selected URL, a model argument, workspace credentials or ambient environment.
enum ChatDocumentWorker {
    enum Failure: Error { case unavailable, invalid, limit }
    enum Format: String { case docx, pptx, xlsx, pdf }
    struct Result: Sendable {
        let metadata: ComponentJSON
        let pixels: Data
    }

    static let edge = 1_600
    private static let metadataLimit = 960 << 10
    private static let sandbox = """
        (version 1)
        (deny default (with no-log))
        (import "dyld-support.sb")
        (allow process-exec (literal (param "PROGRAM")))
        (allow file-read* file-map-executable (literal (param "PROGRAM"))
               (subpath "/usr/lib") (subpath "/System/Library/dyld"))
        (allow file-read* file-write-data (literal "/dev/null"))
        (allow file-read-metadata (path-ancestors (param "PROGRAM")))
        (allow sysctl-read (sysctl-name-prefix "hw.pagesize")
               (sysctl-name "hw.ncpu" "hw.memsize" "hw.logicalcpu" "hw.physicalcpu" "hw.activecpu" "kern.osrelease"))
        """
    private static let pdfFonts = """
        (allow file-read-metadata (subpath "/System/Library/Frameworks/ApplicationServices.framework"))
        (allow file-read*
            (literal "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/ATS.framework/Versions/A/Resources")
            (literal "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/ATS.framework/Versions/A/Resources/ReadOnlyDB/fontregistry.readonly")
            (regex #"^/System/Library/Fonts/.+[.](ttf|ttc|otf)$"))
        """

    private static func executable(_ format: Format) throws -> String {
        guard let binary = Bundle.main.executableURL else { throw Failure.unavailable }
        let location = binary.resolvingSymlinksInPath().deletingLastPathComponent()
        let helpers = location.lastPathComponent == "MacOS"
            ? location.deletingLastPathComponent().appendingPathComponent("Helpers") : location
        let tool = helpers.appendingPathComponent(format == .pdf ? "AidesFormatRunner" : "AidesOffice")
        guard tool.resolvingSymlinksInPath().path == tool.path,
              FileManager.default.isExecutableFile(atPath: tool.path),
              let absolute = realpath(tool.path, nil) else { throw Failure.unavailable }
        defer { free(absolute) }
        return String(cString: absolute)
    }

    @concurrent static func read(_ bytes: Data, as format: Format, page: Int = 1,
                                  sheet: String? = nil) async throws -> Result {
        try Task.checkCancellation()
        guard (1...8 << 20).contains(bytes.count), (1...256).contains(page) else { throw Failure.limit }
        let program = try executable(format)
        let pdf = format == .pdf
        var params = [String: ComponentJSON]()
        if pdf { params["page"] = .number(Double(page)) }
        if format == .xlsx, let sheet {
            guard sheet.utf8.count <= 128 else { throw Failure.invalid }
            params["sheet"] = .string(sheet)
        }
        let header = try JSONEncoder().encode(ComponentJSON.object([
            "profile": .string(pdf ? "chat-pdf" : format.rawValue), "action": .string("inspect"),
            "hasSource": .bool(true), "params": .object(params), "extensionName": .null,
            "sizes": .array([.number(Double(bytes.count))])
        ]))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = ["-D", "PROGRAM=" + program, "-p", sandbox + (pdf ? "\n" + pdfFonts : ""), program]
        process.environment = ["LC_ALL": "C", "DOTNET_EnableDiagnostics": "0", "DOTNET_GCHeapHardLimit": "10000000"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting.fileDescriptor, reader = output.fileHandleForReading.fileDescriptor
        guard fcntl(writer, F_SETFL, O_NONBLOCK) == 0, fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.unavailable }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(10)
        var nextProbe = ContinuousClock.now
        var missed = 0
        func check() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.limit }
            if process.isRunning && .now >= nextProbe {
                var info = proc_taskinfo()
                let size = Int32(MemoryLayout.size(ofValue: info))
                if proc_pidinfo(process.processIdentifier, PROC_PIDTASKINFO, 0, &info, size) == size {
                    missed = 0
                    guard info.pti_resident_size <= 384 << 20 else { throw Failure.limit }
                } else {
                    missed += 1
                    guard missed <= 5 else { throw Failure.unavailable }
                }
                nextProbe = .now + .milliseconds(20)
            }
        }

        var length = UInt32(header.count).bigEndian
        for data in [withUnsafeBytes(of: &length) { Data($0) } + header, bytes] {
            var offset = 0
            while offset < data.count {
                try check()
                let n = data.withUnsafeBytes {
                    Darwin.write(writer, $0.baseAddress?.advanced(by: offset), $0.count - offset)
                }
                if n > 0 { offset += n }
                else if n < 0 && (errno == EAGAIN || errno == EINTR) { try await Task.sleep(for: .milliseconds(5)) }
                else { throw Failure.invalid }
            }
        }
        try input.fileHandleForWriting.close()
        var buffer = [UInt8](repeating: 0, count: 32 << 10)
        var outputBytes = Data()
        let limit = 4 + metadataLimit + (pdf ? edge * edge * 4 : 0)
        while true {
            try check()
            let n = Darwin.read(reader, &buffer, buffer.count)
            if n == 0 { break }
            if n > 0 {
                guard outputBytes.count + n <= limit else { throw Failure.limit }
                outputBytes.append(contentsOf: buffer.prefix(n))
            } else if errno == EAGAIN || errno == EINTR { try await Task.sleep(for: .milliseconds(5)) }
            else { throw Failure.invalid }
        }
        while process.isRunning { try check(); try await Task.sleep(for: .milliseconds(5)) }
        guard process.terminationStatus == 0 else { throw Failure.unavailable }
        return try decode(outputBytes, format: format, page: page)
    }

    static func decode(_ bytes: Data, format: Format, page: Int) throws -> Result {
        let size = bytes.prefix(4).reduce(0) { ($0 << 8) + Int($1) }
        guard (1...metadataLimit).contains(size), bytes.count >= size + 4,
              let envelope = try? ComponentJSONDocument.decode(bytes.subdata(in: 4..<(4 + size)), path: "preview"),
              envelope.objectValue?.count == 2, let meta = envelope["result"], meta.objectValue != nil,
              let count = envelope["size"]?.intValue, count == bytes.count - size - 4 else { throw Failure.invalid }
        if format == .pdf {
            guard let width = meta["width"]?.intValue, let height = meta["height"]?.intValue,
                  (1...edge).contains(width), (1...edge).contains(height), count == width * height * 4,
                  meta["page"]?.intValue == page, let pages = meta["pages"]?.intValue,
                  (1...256).contains(pages), (1...pages).contains(page) else { throw Failure.invalid }
        } else if count != 0 { throw Failure.invalid }
        return Result(metadata: meta, pixels: Data(bytes.suffix(count)))
    }
}

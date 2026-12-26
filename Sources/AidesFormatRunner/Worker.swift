import AidesCore
import Foundation

enum FormatFailure: String, Error {
    case invalid, denied, limit, unavailable, failed
}

struct FormatResult {
    let result: ComponentJSON
    let bytes: Data?
    init(_ result: ComponentJSON, bytes: Data? = nil) {
        self.result = result
        self.bytes = bytes
    }
}

struct FormatJob {
    let action: String
    let params: ComponentJSON
    let files: [Data]
    let hasSource: Bool
    let extensionName: String?

    private static func read(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try FileHandle.standardInput.read(upToCount: count - data.count),
                  !chunk.isEmpty else { throw FormatFailure.invalid }
            data.append(chunk)
        }
        return data
    }

    static func receive() throws -> FormatResult {
        let count = try read(4).reduce(0) { $0 << 8 | Int($1) }
        guard (2...(514 << 10)).contains(count) else { throw FormatFailure.limit }
        let request = try ComponentJSONDocument.decode(read(count), path: "format", maxDepth: 34)
        guard let profile = request["profile"]?.stringValue,
              let action = request["action"]?.stringValue, ["inspect","transform","render"].contains(action),
              let params = request["params"], params.objectValue != nil,
              let source = request["hasSource"]?.boolValue,
              let sizes = request["sizes"]?.arrayValue, sizes.count <= 16,
              !source || !sizes.isEmpty else { throw FormatFailure.invalid }
        var remaining = 32 << 20
        let files = try sizes.map { size in
            guard let count = size.intValue, count >= 0, count <= remaining else { throw FormatFailure.limit }
            remaining -= count
            return try read(count)
        }
        let job = Self(action: action, params: params, files: files, hasSource: source,
                       extensionName: request["extensionName"]?.stringValue)
        switch profile {
        case "preview": return try PreviewFormat.run(job)
        case "chat-pdf": return try PreviewFormat.chatPage(job)
        case "ocr-raster": return try OCRRaster.run(job)
        case "text": return try TextFormat.run(job)
        case "pdf": return try PDFFormat.run(job)
        case "data": return try DataFormat.run(job)
        default: throw FormatFailure.unavailable
        }
    }
}

@main
enum FormatWorker {
    static func main() throws {
        #if DEBUG
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--probe" {
            try probe(CommandLine.arguments[2])
            return
        }
        #endif
        let header: Data
        let bytes: Data
        do {
            let answer = try FormatJob.receive()
            let body = answer.bytes ?? Data()
            guard body.count <= 32 << 20, answer.result.objectValue != nil else { throw FormatFailure.limit }
            let data = try JSONEncoder().encode(ComponentJSON.object([
                "result":answer.result, "size":.number(Double(body.count))
            ]))
            guard data.count <= 960 << 10 else { throw FormatFailure.limit }
            header = data
            bytes = body
        } catch {
            let reason = (error as? FormatFailure) ?? .invalid
            header = try JSONEncoder().encode(["error":reason.rawValue])
            bytes = Data()
        }
        var prefix = UInt32(header.count).bigEndian
        let output = FileHandle.standardOutput
        try output.write(contentsOf: withUnsafeBytes(of: &prefix) { Data($0) })
        try output.write(contentsOf: header)
        try output.write(contentsOf: bytes)
    }

    #if DEBUG
    private static func probe(_ path: String) throws {
        // Diagnostic only. This switch is not exposed through the job protocol.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        do { try child.run(); child.waitUntilExit(); throw FormatFailure.failed }
        catch is FormatFailure { throw FormatFailure.failed }
        catch {}
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd >= 0 {
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            address.sin_port = UInt16(1).bigEndian
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == -1, errno == EPERM else { throw FormatFailure.failed }
        } else if errno != EPERM { throw FormatFailure.failed }
        guard open(path, O_RDONLY) == -1, errno == EPERM,
              open(path, O_WRONLY) == -1, errno == EPERM,
              getenv("HOME") == nil else { throw FormatFailure.failed }
        try FileHandle.standardOutput.write(contentsOf: Data("isolated".utf8))
    }
    #endif
}

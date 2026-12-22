import AidesCore
import CoreGraphics
import Foundation
import Vision

enum OCRHost {
    static func execute(_ request: HostRequest, directory: URL, capacity: FormatCapacity = .shared) async throws -> CJ {
        guard request.capability == "system", request.action == "ocr", request.profile == nil
        else { throw ComponentAdapterError.denied }
        guard let input = request.input.objectValue, Set(input.keys).isSubset(of: ["resource", "handle", "page"]),
              let handle = input["handle"]?.stringValue, let page = input["page"]?.intValue,
              (1...500).contains(page) else { throw ComponentAdapterError.invalid }
        let scope = try await HostFiles.scope(request)
        let file = try await HostFileVault.shared.resolve(handle, scope: scope, action: "read")
        guard (file.name as NSString).pathExtension.lowercased() == "pdf" else {
            throw ComponentAdapterError.invalid
        }
        let check: @Sendable () async throws -> Void = {
            _ = try await HostFiles.stream(request, handle: handle, limit: 0, range: 0..<0) { _ in }
        }
        return try await capacity.withSlot {
            // Allow Vision to compile its on-device model on first use, but
            // share one budget with PDF rendering under the client's timeout.
            let deadline = ContinuousClock.now + .seconds(30)
            let data = try await HostFiles.read(request, handle: handle, limit: FormatRegistration.maxBytes)
            let job = FormatInvocation(ocrHandle: handle, page: page)
            let raster = try await job.run([data], directory: directory, check: check)
            let result = try await recognize(raster, page: page, deadline: deadline, check: check)
            try await check()
            return result
        }
    }

    static func recognize(_ raster: FormatInvocation.Output, page: Int,
                          deadline: ContinuousClock.Instant = .now + .seconds(30),
                          check: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        guard raster.result.objectValue?.count == 3, raster.result["page"] == .int(page),
              let width = raster.result["width"]?.intValue, (1...2048).contains(width),
              let height = raster.result["height"]?.intValue, (1...2048).contains(height),
              raster.bytes.count == width * height,
              let provider = CGDataProvider(data: raster.bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: [], provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent)
        else { throw ComponentAdapterError.invalid }
        try await check()
        guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
        return try await withThrowingTaskGroup(of: CJ.self) { group in
            group.addTask {
                var detector = RecognizeTextRequest()
                detector.recognitionLevel = .accurate
                detector.recognitionLanguages = [.init(identifier: "zh-Hans"), .init(identifier: "en-US")]
                detector.automaticallyDetectsLanguage = true
                let observations: [RecognizedTextObservation]
                do { observations = try await detector.perform(on: image) }
                catch is CancellationError { throw CancellationError() }
                catch { throw ComponentAdapterError.unavailable }
                try await check()
                guard ContinuousClock.now < deadline, observations.count <= 512 else {
                    throw ComponentAdapterError.limit
                }
                let lines = observations.compactMap { $0.topCandidates(1).first }
                return try projection(page: page, lines: lines.map { ($0.string, Double($0.confidence)) })
            }
            group.addTask {
                while true {
                    try await Task.sleep(for: .milliseconds(100))
                    guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
                    try await check()
                }
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw ComponentAdapterError.failed }
            return result
        }
    }

    static func projection(page: Int, lines: [(String, Double)]) throws -> CJ {
        guard lines.count <= 512 else { throw ComponentAdapterError.limit }
        var text = "", sum = 0.0
        for (index, line) in lines.enumerated() {
            guard !line.0.contains(where: \.isNewline), (0...1).contains(line.1) else { throw ComponentAdapterError.invalid }
            if index > 0 { text += "\n" }
            guard line.0.utf8.count <= (64 << 10) - text.utf8.count else { throw ComponentAdapterError.limit }
            text += line.0
            sum += line.1
        }
        return .object(["page": .int(page), "ocr": .bool(true), "text": .string(text),
                        "confidence": .number(lines.isEmpty ? 0 : sum / Double(lines.count))])
    }
}

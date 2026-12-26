import AidesCore
import AppKit
import CryptoKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// The trace records only public resource identities from a disposable host.
@MainActor private final class Trace {
    private var origin = DispatchTime.now().uptimeNanoseconds
    private var starts = [(ComponentClient.Payload, String, UInt64)]()
    private var count = 0
    private(set) var phase = ""
    private(set) var decodes = 0
    var ms: Int { elapsed(origin) }

    func start(_ name: String) {
        phase = name
        origin = DispatchTime.now().uptimeNanoseconds
    }

    private func elapsed(_ start: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }

    func attach(to host: CenterEvidenceHost, pipeline: ImagePipeline, offline: Bool) {
        host.permitUpdateCheck = true
        host.beforeReply = { [self] payload in
            count += 1
            starts.append((payload, phase, origin))
            let operation = (payload["kind"] ?? payload["action"])?.stringValue
            let delay = switch operation {
            case "updates": 180
            case "index": payload["kind"] == nil ? 40 : 280
            case "artworkIndex": 280
            case "asset", "artworkAsset": 150 + (count % 4) * 38
            case "detail": 260
            default: 40
            }
            print("S,\(phase),\(ms),\(operation ?? "-"),\(payload["sha256"]?.stringValue ?? "")")
            try await Task.sleep(for: .milliseconds(delay))
            if offline && payload["action"] == .string("center") { throw URLError(.notConnectedToInternet) }
        }
        host.onResponse = { [self] payload, bytes in
            guard let index = starts.firstIndex(where: { $0.0 == payload }) else { return }
            let (_, name, stamp) = starts.remove(at: index)
            let action = payload["action"]?.stringValue ?? ""
            let kind = payload["kind"]?.stringValue ?? action
            let fields = ["R", name, String(elapsed(stamp)), action, kind,
                          payload["locale"]?.stringValue ?? "", payload["component"]?.stringValue ?? "",
                          payload["asset"]?.stringValue ?? "", String(payload["scale"]?.intValue ?? 0),
                          String(bytes), payload["sha256"]?.stringValue ?? ""]
            print(fields.joined(separator: ","))
        }
        pipeline.onEvent = { [self] event, file in
            if event == "decode" { decodes += 1 }
            print("I,\(phase),\(ms),\(event),\(file.resource),\(file.kind),\(file.scale),\(file.format.rawValue),\(file.bytes),\(file.digest)")
        }
    }
}

@main @MainActor private struct Recorder {
    static let size = CGSize(width: 1160, height: 780)
    static let output = URL(filePath: CommandLine.arguments[3])
    static let trace = Trace()
    static let write = DispatchQueue(label: "artwork.replay.png")

    static func main() async throws {
        _ = NSApplication.shared
        let args = CommandLine.arguments
        let mode = ProcessInfo.processInfo.environment["SCENARIO"] ?? "seed"
        try #require(["seed", "offline", "disk", "empty", "png"].contains(mode))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let local = DesktopLocalization.shared
        let domain = UserDefaults.argumentDomain
        let original = local.preferences.volatileDomain(forName: domain)
        defer { local.preferences.setVolatileDomain(original, forName: domain) }
        let host = try CenterEvidenceHost(snapshot: URL(filePath: args[1]), feed: URL(filePath: args[2]),
                                          mode: mode == "png" ? .pngOnly : .normal)
        let updates = DesktopUpdates()
        let disk = mode == "disk" ? URL(filePath: args[4], directoryHint: .isDirectory) : nil
        let pipeline = ImagePipeline(store: ImageStore(directory: disk))
        let seed = mode == "seed" || mode == "offline"
        func model() -> CenterModel {
            let media = CenterMedia(pipeline: pipeline, useSeed: seed)
            return CenterModel(workspace: host.workspace, client: host.client(), media: media)
        }

        do {
            language(.simplifiedChinese, local)
            if mode == "disk" || mode == "png" {
                // Match a valid layout without populating a single pixel.
                for selection in [AppLanguage.english, .simplifiedChinese] {
                    language(selection, local)
                    let known = model()
                    await known.load()
                    try #require(known.media.index != nil && host.imageRequests.isEmpty)
                    known.reset()
                }
            }
            trace.attach(to: host, pipeline: pipeline, offline: mode == "offline")
            let first = model()
            trace.start("open")
            let window = makeWindow(host, first, updates)
            try await sample(window, first, 2100)
            try #require(!first.entries.isEmpty)
            trace.start("detail")
            first.open(try #require(first.entries.first { $0.shortID == "weather" }))
            try await sample(window, first, 950)
            trace.start("back")
            first.back()
            try await sample(window, first, 530)
            window.contentView = nil
            window.close()
            try await Task.sleep(for: .milliseconds(130))

            let next = model()
            trace.start("reopen")
            let second = makeWindow(host, next, updates)
            try await sample(second, next, 1950)
            trace.start("language")
            let before = host.requests.count
            language(.english, local)
            try await sample(second, next, 1950)
            try #require(host.requests.dropFirst(before).contains { $0["action"] == .string("index") })
            try #require(next.media.index?.text("locale") == "en" || mode == "offline")
            trace.start("notice")
            let oldStamp = updates.noticeStamp
            let session = try #require(ComponentUpdateHost.current(host.workspace))
            let target = ComponentUpdateHost(workspace: host.workspaceID, device: session.device,
                                             address: session.address, reset: session.reset)
            updates.check(currentHost: { target }, client: host.client(), application: { updates.finishAppCheck(.current) })
            try await sample(second, next, 2200)
            try #require(oldStamp != updates.noticeStamp)
            guard case .checked(let rows) = updates.componentResult(for: target) else { throw URLError(.badServerResponse) }
            print("N,notice,checked,\(rows.count)")
            second.contentView = nil
            second.close()
        }
        write.sync {}
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 { print("M,peak_rss_bytes,\(usage.ru_maxrss)") }
        print("M,\(mode),\(trace.decodes),\(host.imageRequests.count)")
    }

    static func language(_ language: AppLanguage, _ local: DesktopLocalization) {
        // An AppKit layout can run outside the recorder's TaskLocal scope.
        // Notify the very same observable seen there, with process-only defaults.
        let defaults = local.preferences, domain = UserDefaults.argumentDomain
        var options = defaults.volatileDomain(forName: domain)
        options["aides.language"] = language.rawValue
        local.withMutation(keyPath: \.language) {
            defaults.setVolatileDomain(options, forName: domain)
        }
    }

    static func makeWindow(_ host: CenterEvidenceHost, _ model: CenterModel, _ updates: DesktopUpdates) -> NSWindow {
        let root = WorkspaceComponents(workspace: host.workspace, review: .constant(nil), client: model.client, model: model)
            .environment(updates)
            .environment(\.centerAreaClient, CenterAreaClientProvider { host.client(area: $0) })
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.desktopTypography, DesktopTypography())
            .environment(\.desktopAccent, DesktopAccent(.blue))
            .environment(\.colorScheme, .light)
            .font(DesktopTypography().uiFont(.body))
            .tint(.blue)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: root)
        return window
    }

    static func sample(_ window: NSWindow, _ model: CenterModel, _ duration: Int) async throws {
        let view = try #require(window.contentView)
        var lastHash = ""
        var name = ""
        repeat {
            let tick = trace.ms
            try autoreleasepool {
                view.layoutSubtreeIfNeeded()
                try #require(!window.isVisible && view.bounds.size == size)
                let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width),
                    pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                view.cacheDisplay(in: view.bounds, to: image)
                let data = Data(bytes: try #require(image.bitmapData), count: image.bytesPerRow * image.pixelsHigh)
                let hash = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
                if hash != lastHash {
                    name = "\(trace.phase)-\(tick).png"
                    let path = output.appending(path: name)
                    let row = image.bytesPerRow, width = image.pixelsWide, height = image.pixelsHigh
                    write.async {
                        autoreleasepool {
                            guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                colorSpaceName: .deviceRGB, bytesPerRow: row, bitsPerPixel: 0),
                                  let buffer = out.bitmapData else { fatalError("Could not allocate frame") }
                            data.copyBytes(to: buffer, count: data.count)
                            guard let png = out.representation(using: .png, properties: [:]),
                                  (try? png.write(to: path)) != nil else { fatalError("Could not save frame") }
                        }
                    }
                    lastHash = hash
                }
                let daily = model.daily.map(\.shortID).joined(separator: "|")
                let feature = model.feature?.fieldID ?? "-"
                let layout = "\(model.locale),\(model.catalog != nil ? 1 : 0),\(feature),\(model.topics.count),\(daily)"
                print("F,\(trace.phase),\(tick),\(trace.ms),\(layout),\(model.offset),\(hash),\(name),\(window.backingScaleFactor)")
            }
            try await Task.sleep(for: .milliseconds(max(2, 33 - trace.ms + tick)))
        } while trace.ms < duration
    }
}

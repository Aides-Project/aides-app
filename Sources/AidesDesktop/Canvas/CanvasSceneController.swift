import AidesCore
import AppKit
import CryptoKit
import WebKit

enum SceneFailure: Error { case resources, unavailable, limit, invalid }

enum CanvasSceneResources {
    static func source(in bundle: Bundle) throws -> String {
        func read(_ name: String, _ sha: String) throws -> String {
            guard let url = bundle.url(forResource: name, withExtension: nil),
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize,
                  size <= 600_000, let bytes = try? Data(contentsOf: url), bytes.count == size,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == sha,
                  let string = String(data: bytes, encoding: .utf8) else { throw SceneFailure.resources }
            return string
        }
        _ = try read("Three-License.txt", "bfe119ea4fd413f5f7ca3fcd63adb0c4a073ed39daa2fe7d3e6b769e21272601")
        let library = try read("Three.js", "e188fac96983c087c1adca1fb0af796bb8069be0bf27948ef7d179ffcacd1033")
        return try library + "\n" + read("CanvasScene.js", "966a7df732f506439391adfdb852096e62dd0037b943879ce1648bb49028e83e")
    }

    static func packaged() throws -> String {
        let name = "Aides_AidesDesktop.bundle"
        if let root = Bundle.main.resourceURL {
            let path = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: path.path) {
                guard (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                      let bundle = Bundle(url: path) else { throw SceneFailure.resources }
                return try source(in: bundle)
            }
        }
        #if SWIFT_PACKAGE
        // Avoid Bundle.module's fatalError when a distributed bundle is missing.
        guard Bundle.main.bundleURL.pathExtension != "app", let executable = Bundle.main.executableURL,
              let bundle = Bundle(url: executable.deletingLastPathComponent().appendingPathComponent(name))
        else { throw SceneFailure.resources }
        return try source(in: bundle)
        #else
        return try source(in: .main)
        #endif
    }
}

/// Never load an artifact as a document. The only page is constant host markup,
/// isolated user scripts have no native message handler, and the page has no script rights.
private final class SceneBrowser: WKWebView {
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), ["v", "x", "c", "s", "p"].contains(event.charactersIgnoringModifiers) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
@Observable
final class CanvasSceneController {
    private(set) var failure: SceneFailure?
    private(set) var ready = false
    @ObservationIgnored private var runtime: SceneRuntime?
    @ObservationIgnored private weak var container: NSView?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var pending: (scene: ComponentJSON, paused: Bool)?
    @ObservationIgnored private static let live = NSHashTable<CanvasSceneController>.weakObjects()

    func display(_ scene: ComponentJSON, paused: Bool, in view: NSView) {
        guard failure == nil else { return }
        if pending?.scene != scene {
            do { try CanvasValidators.validateScene(scene) } catch { fail(.invalid); return }
        }
        container = view
        pending = (scene, paused)
        if runtime == nil {
            guard preparation == nil else { return }
            guard Self.live.count < 3 else { fail(.limit); return }
            Self.live.add(self)
            preparation = Task { [weak self] in
                do {
                    let source = try CanvasSceneResources.packaged()
                    let rules = try await SceneRuntime.blockRequests()
                    guard !Task.isCancelled, let self, let container, let pending else { return }
                    let host = SceneRuntime(source: source, rules: rules, owner: self)
                    runtime = host
                    host.attach(to: container, scene: pending.scene, paused: pending.paused)
                    host.start()
                } catch {
                    if !Task.isCancelled { self?.fail(error as? SceneFailure ?? .unavailable) }
                }
            }
        } else {
            runtime?.attach(to: view, scene: scene, paused: paused)
        }
    }

    func detach(_ view: NSView) {
        guard container === view else { return }
        container = nil
        preparation?.cancel()
        preparation = nil
        runtime?.detach()
        if runtime == nil { Self.live.remove(self) }
    }

    func stop() {
        preparation?.cancel()
        preparation = nil
        runtime?.stop()
        runtime = nil
        container = nil
        pending = nil
        ready = false
        failure = nil
        Self.live.remove(self)
    }

    fileprivate func fail(_ reason: SceneFailure) {
        stop()
        failure = reason
    }

    fileprivate func didRender() { ready = true }

    func move(x: Double = 0, y: Double = 0, zoom: Double = 1) {
        runtime?.move(x: x, y: y, zoom: zoom)
    }

    func reset() { runtime?.reset() }

    func png() async throws -> Data {
        guard ready, let runtime, container != nil else { throw SceneFailure.unavailable }
        let before = pending?.scene
        let image = try await runtime.png()
        guard self.runtime === runtime, pending?.scene == before, container != nil,
              !Task.isCancelled else { throw CancellationError() }
        return image
    }
}

@MainActor
private final class SceneRuntime: NSObject, WKNavigationDelegate, WKUIDelegate {
    private weak var owner: CanvasSceneController?
    private let browser: SceneBrowser
    private let world = WKContentWorld.world(name: UUID().uuidString)
    private var loaded = false
    private var initialNavigation = true
    private var latest: ComponentJSON?
    private var displayed: ComponentJSON?
    private var paused = true
    private var displayedPause: Bool?
    private var sending = false
    private var watchdog: Task<Void, Never>?
    private var awaitingHeartbeat = false

    static func blockRequests() async throws -> WKContentRuleList {
        // A single, public, content-independent rule. No artifact or identifier
        // goes into the compiled rule list. Block every subresource scheme.
        let rule = #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}}]"#
        guard let result = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "AidesOfflineSceneV1", encodedContentRuleList: rule
        ) else { throw SceneFailure.unavailable }
        return result
    }

    init(source: String, rules: WKContentRuleList, owner: CanvasSceneController) {
        self.owner = owner
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.add(rules)
        config.userContentController.addUserScript(WKUserScript(
            source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world
        ))
        browser = SceneBrowser(frame: .zero, configuration: config)
        super.init()
        browser.navigationDelegate = self
        browser.uiDelegate = self
        browser.allowsLinkPreview = false
        browser.allowsMagnification = false
        browser.allowsBackForwardNavigationGestures = false
        browser.unregisterDraggedTypes()
    }

    func start() {
        browser.loadHTMLString("""
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; base-uri 'none'; form-action 'none'; frame-src 'none'; connect-src 'none'; object-src 'none'; script-src 'none'; style-src 'unsafe-inline'">
        <style>html,body,canvas{margin:0;width:100%;height:100%;display:block;overflow:hidden;-webkit-user-select:none;touch-action:none}canvas{cursor:grab}canvas:active{cursor:grabbing}</style>
        <canvas width="1" height="1"></canvas>
        """, baseURL: nil)
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                guard loaded, !awaitingHeartbeat else { owner?.fail(.unavailable); return }
                awaitingHeartbeat = true
                browser.callAsyncJavaScript("return sceneHost.healthy()", in: nil, in: world) { [weak self] result in
                    self?.awaitingHeartbeat = false
                    if (try? result.get() as? Bool) != true { self?.owner?.fail(.unavailable) }
                }
            }
        }
    }

    func attach(to view: NSView, scene: ComponentJSON, paused: Bool) {
        if browser.superview !== view {
            browser.removeFromSuperview()
            browser.frame = view.bounds
            browser.autoresizingMask = [.width, .height]
            view.addSubview(browser)
        }
        latest = scene
        self.paused = paused
        flush()
    }

    func detach() {
        paused = true
        flush()
        browser.removeFromSuperview()
    }

    private func flush() {
        guard loaded, !sending, let latest, displayed != latest || displayedPause != paused else { return }
        let newScene = displayed != latest
        let freeze = paused
        var arguments: [String: Any] = ["freeze": freeze, "data": NSNull()]
        if newScene {
            guard let data = try? JSONEncoder().encode(latest), data.count <= CanvasLimits.outputBytes,
                  let json = try? JSONSerialization.jsonObject(with: data) else { owner?.fail(.invalid); return }
            arguments["data"] = json
        }
        sending = true
        browser.callAsyncJavaScript("return sceneHost.apply(data, freeze)", arguments: arguments, in: nil, in: world) {
            [weak self] result in
            guard let self, let owner else { return }
            sending = false
            guard (try? result.get() as? Bool) == true else { owner.fail(.unavailable); return }
            displayed = latest
            displayedPause = freeze
            owner.didRender()
            flush()
        }
    }

    func move(x: Double, y: Double, zoom: Double) {
        guard loaded else { return }
        browser.callAsyncJavaScript("sceneHost.move(dx,dy,z)", arguments: ["dx": x, "dy": y, "z": zoom], in: nil, in: world)
    }

    func reset() {
        guard loaded else { return }
        browser.callAsyncJavaScript("sceneHost.reset()", in: nil, in: world)
    }

    func png() async throws -> Data {
        guard !sending, displayed == latest, displayedPause == paused,
              let base64 = try await browser.callAsyncJavaScript("return sceneHost.png()", contentWorld: world) as? String,
              base64.utf8.count < 12_000_000, let data = Data(base64Encoded: base64),
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), owner != nil else { throw SceneFailure.unavailable }
        return data
    }

    func stop() {
        owner = nil
        watchdog?.cancel()
        watchdog = nil
        if loaded { browser.callAsyncJavaScript("sceneHost.stop()", in: nil, in: world) }
        browser.stopLoading()
        browser.removeFromSuperview()
        browser.configuration.userContentController.removeAllUserScripts()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard initialNavigation, action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload,
              action.request.url?.absoluteString == "about:blank" else { return .cancel }
        initialNavigation = false
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        response.isForMainFrame && response.response.url?.absoluteString == "about:blank" && response.canShowMIMEType ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        flush()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { owner?.fail(.unavailable) }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision { .deny }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }
}

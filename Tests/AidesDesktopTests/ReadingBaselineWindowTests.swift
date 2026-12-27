#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// Re-run on either side of a renderer change. This is a native reader
/// comparison only. These local text inputs do not assert server provenance,
/// grant data access, or stand in for a completed task or an edit receipt.
@MainActor
struct ReadingBaselineWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_READING_BASELINE"] != nil))
    func compareNativeReadingSurfaces() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_READING_BASELINE"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        let contents = try FileManager.default.contentsOfDirectory(atPath: output.path)
        try #require(contents.isEmpty, "Use a fresh, empty evidence directory")
        for narrow in [false, true] {
            try await Self.withLanguage(narrow ? .english : .simplifiedChinese) {
                try await capturePages(in: output, narrow: narrow)
            }
        }
    }

    /// AppKit resolves labels outside Swift Testing's task-local context.
    /// Run these opt-in capture suites serially in a dedicated test process.
    static func withLanguage(_ language: AppLanguage, body: () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let original = defaults.volatileDomain(forName: domain)
        defer { defaults.setVolatileDomain(original, forName: domain) }
        var arguments = original
        arguments["aides.language"] = language.rawValue
        defaults.setVolatileDomain(arguments, forName: domain)
        try await body()
    }

    private func capturePages(in output: URL, narrow: Bool) async throws {
        let width: CGFloat = narrow ? 460 : 864
        let type = narrow ? DesktopTypography(ui: 16, code: 16, content: 20) : DesktopTypography()
        let variant = narrow ? "en-460-dark-20" : "zh-864-light-16"
        let model = ModelProfile(name: "Aides", kind: .mock, endpoint: "", model: "reading-fixture")
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        workspace.state.models = [model]
        for page in Self.pages(english: narrow) {
            var chat = Chat(title: "Reading", role: .task)
            chat.modelID = model.id
            let reply = Message(page.blocks.map(\.fallback).joined(separator: "\n"), role: .assistant,
                                presentation: .init(blocks: page.blocks))
            try #require(reply.presentation?.blocks == page.blocks)
            chat.messages = [Message(page.question, role: .user), reply]
            workspace.state.chats = [chat]
            let start = ContinuousClock.now
            let timeline = ChatTimelineFixture(workspace: workspace, chat: chat, width: width, height: 960,
                                                dark: narrow, type: type, selection: SelectionContext(workspace: workspace, workspaceID: nil, client: nil, ask: nil, active: { true }))
            defer { timeline.window.close() }
            try await timeline.settle {
                timeline.find(SelectionTextView.self).contains { $0.string.contains(page.anchor) }
            }
            let elapsed = start.duration(to: .now)
            // The graph prepares off the main actor after the row becomes visible.
            try await Task.sleep(for: .milliseconds(400))
            try await timeline.settle()
            let name = "\(page.name)-\(variant)"
            let image = output.appending(path: name + ".png")
            try timeline.capture(to: image)
            let png = try Data(contentsOf: image)
            let bitmap = try #require(NSBitmapImageRep(data: png))
            #expect(bitmap.pixelsWide == Int(width))
            #expect(bitmap.pixelsHigh == 960)
            let texts = timeline.find(SelectionTextView.self)
            let lines = texts.compactMap { text -> String? in
                guard let attributed = text.textStorage, attributed.length > 0 else { return nil }
                let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                let frame = text.convert(text.bounds, to: timeline.host)
                return "\(font?.pointSize ?? 0)\t\(frame.minX)\t\(frame.minY)\t\(frame.width)\t\(frame.height)"
            }
            let geometry = "font\tx\ty\twidth\theight\n" + lines.joined(separator: "\n") + "\n"
            try Data(geometry.utf8).write(to: output.appending(path: name + ".tsv"), options: .withoutOverwriting)
            print("Reading baseline \(name) first text including poll \(elapsed), PNG \(png.count) bytes")
        }
    }

    struct Page {
        let name: String
        let question: String
        let anchor: String
        let blocks: [MessageBlock]
    }

    static func pages(english: Bool) -> [Page] {
        func block(_ id: String, _ kind: String, _ text: String) -> MessageBlock {
            .init(id: id, kind: kind, fallback: text, text: text)
        }
        let summary = english ? """
        # Seven days of reading

        You read for **280 minutes** this week, averaging **40 minutes** a day.

        ## Weekends and weekdays

        - Saturday was the longest session at 65 minutes.
        - Thursday was the shortest at 20 minutes.

        | Period | Minutes |
        | --- | ---: |
        | Weekdays | 170 |
        | Weekend | 110 |
        | Total | 280 |
        """ : """
        # 一周阅读手记

        这周共读了 **280 分钟**，平均每天 **40 分钟**。

        ## 工作日与周末

        - 周六读了 65 分钟，是本周最长的一次。
        - 周四只读了 20 分钟，是本周最短的一次。

        | 时段 | 总时长（分钟） |
        | --- | ---: |
        | 工作日 | 170 |
        | 周末 | 110 |
        | 合计 | 280 |
        """
        let math = english
            ? #"With $x_i$ minutes on day $i$, the daily mean is $\bar{x}$."#
            : #"用 $x_i$ 表示每天的阅读时长，七天相加是 280 分钟。除以 7，得到平均值 $\bar{x}$。"#
        let code = """
        ```python
        from statistics import mean

        minutes = [25, 40, 55, 20, 30, 65, 45]
        print(mean(minutes))
        ```
        """
        return [
            Page(name: "summary", question: english ? "How much did I read?" : "这周读了多久？",
                 anchor: "280", blocks: [block("summary", "markdown", summary)]),
            Page(name: "math", question: english ? "How variable were my sessions?" : "每天的阅读时间差别大吗？",
                 anchor: english ? "minutes" : "阅读时长", blocks: [
                    block("intro", "markdown", math),
                    block("mean", "math", #"\bar{x} = \frac{1}{7}\,\sum_{i=1}^{7} x_i = \frac{280}{7} = 40"#),
                    block("sigma", "math", #"\sigma = \sqrt{\frac{1}{7}\,\sum\limits_{i=1}^{7}(x_i-\bar{x})^2} \approx 15.12"#),
                    block("vector", "math", #"\hat{v} = \frac{\vec{v}}{\lVert\vec{v}\rVert}"#),
                    block("absolute", "math", #"|x| = \begin{cases}x,&x\ge 0\\-x,&x<0\end{cases}"#)
                 ]),
            Page(name: "process", question: english ? "How does this work?" : "计算过程是什么？",
                 anchor: "Python", blocks: [
                    block("script", "markdown", (english ? "Calculate the mean in Python." : "用 Python 算出日均值。") + "\n\n" + code),
                    block("flow", "mermaid", english
                          ? "flowchart LR\n  A[Daily log] --> B[Mean]\n  B --> C[Weekly report]"
                          : "flowchart LR\n  A[每日记录] --> B[计算日均]\n  B --> C[生成周报]")
                 ])
        ]
    }
}
#endif

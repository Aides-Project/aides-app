import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct SystemMonitorWidgetFaceTests {
    private func page(chinese: Bool, includePressure: Bool = true) throws -> ComponentPage {
        func field(_ key: String) -> ComponentJSON {
            .object(["type": .string("stat"), "source": .string("stats"), "fields": .array([.string(key)])])
        }
        var controls = [field("cpuPercent"), field("timestamp"), field("device")]
        if includePressure { controls.append(field("pressure")) }
        let content = ComponentJSON.object([
            "title": .string("Monitor"), "presentationVersion": .number(3),
            "dataSources": .array([.object(["id": .string("stats"), "operation": .string("sample")])]),
            "layout": .array([.object(["type": .string("row"), "children": .array(controls)])])
        ])
        let english = ComponentJSON.object(["metric.pressure": .string("Memory pressure"),
            "ui.system.paired": .string("Paired Mac"), "ui.system.warning": .string("Warning"),
            "ui.system.collecting": .string("Collecting…")])
        let simplified = ComponentJSON.object(["metric.pressure": .string("内存压力"),
            "ui.system.paired": .string("已配对的 Mac"), "ui.system.warning": .string("警告"),
            "ui.system.collecting": .string("正在采集…")])
        return try ComponentPage(content, tables: ["en": english, "zh-Hans": simplified],
                                 preferences: [chinese ? "zh-Hans" : "en"])
    }

    private let reading = ComponentJSON.object([
        "cpuStatus": .string("ready"), "cpuPercent": .number(0), "pressure": .string("warning"),
        "timestamp": .string("2026-12-23T01:02:03Z"), "device": .string("paired"),
        "memoryTotalBytes": .number(64_000_000_000), "private": .string("SECRET")
    ])

    private func payload(_ rows: [ComponentJSON]) -> [String: ComponentJSON] {
        ["stats": .object(["items": .array(rows)])]
    }

    private func states(_ size: WidgetGridSize, chinese: Bool) throws -> [WidgetFaceModel] {
        let face = SystemMonitorWidgetFace(title: chinese ? "系统快照" : "Snapshot", size: size, presentation: nil)
        let page = try page(chinese: chinese)
        let live = face.snapshot(page: page, data: payload([reading]), device: "Lab", locale: Locale(identifier: "en_US"))
        let empty = face.snapshot(page: page, data: payload([]), device: "Lab")
        let error = face.snapshot(page: page, data: payload([reading, reading]), device: "Lab")
        let issue = SystemMonitorWidgetFace.failure(ServerError.response(status: 403, message: "SECRET"))
        let denied = face.status(issue.state, issue.message)
        return [live, empty, error, denied]
    }

    @Test(arguments: WidgetGridSize.allCases, [false, true])
    func boundedLiveSnapshotAndFourStates(_ size: WidgetGridSize, _ chinese: Bool) throws {
        let models = try states(size, chinese: chinese)
        #expect(models.map(\.state) == [.normal, .empty, .error, .denied])
        #expect(models.allSatisfy { $0.size == size && !$0.accessibilityLabel.contains("SECRET") })
        #expect(models.dropFirst().allSatisfy { $0.rows.isEmpty && $0.message != nil && !$0.accessibilityLabel.contains("Lab") })
        let live = models[0]
        #expect(live.rows.first?.value == "0%")
        #expect(live.rows.first?.title.contains("Lab") == true)
        #expect(!live.accessibilityLabel.contains("GB"))
        try #require(live.rows.count == (size == .small ? 1 : 3))
        if size != .small {
            #expect(live.rows[1].title == (chinese ? "内存压力" : "Memory pressure"))
            #expect(live.rows[1].value == (chinese ? "警告" : "Warning"))
        }
        if size == .large {
            #expect(live.rows.last?.value == (chinese ? "已配对的 Mac" : "Paired Mac"))
        }
        let page = try page(chinese: chinese, includePressure: false)
        let cold = reading.updating("cpuStatus", .string("collecting"))
        let face = SystemMonitorWidgetFace(title: "System", size: size, presentation: nil)
        let partial = face.snapshot(page: page, data: payload([cold]), device: "Lab")
        #expect(partial.rows.first?.value == (chinese ? "正在采集…" : "Collecting…"))
        #expect(!partial.accessibilityLabel.contains(chinese ? "警告" : "Warning"))
        #expect(face.snapshot(page: page, data: [:], device: "Lab").state == .error)
    }

    @Test func liveDataHonorsTheDeclaredCapWithoutUsingTheSample() throws {
        let template = Data("""
        {"size":"medium","widgetPresentation":{"version":1,
          "variants":{"small":{"maxRows":1},"medium":{"maxRows":1},"large":{"maxRows":2}},
          "sample":{"rows":[{"title":"@l10n:preview.name","value":"@l10n:preview.value"}]}}}
        """.utf8)
        let content = try ComponentJSONDocument.decode(template, path: "widgets/summary.json")
        let presentation = try #require(try WidgetPresentation.parse(content))
        let page = try page(chinese: false)
        for size in WidgetGridSize.allCases {
            let face = SystemMonitorWidgetFace(title: "Lab", size: size, presentation: presentation)
            let model = face.snapshot(page: page, data: payload([reading]), device: "Mac")
            #expect(model.rows.count == presentation.maxRows(for: size))
            #expect(!model.accessibilityLabel.contains("preview"))
            #expect(face.snapshot(page: page, data: payload([]), device: "Mac").rows.isEmpty)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func renderAllFootprintsWithoutInvokingControls() throws {
        var actions = 0
        for size in WidgetGridSize.allCases {
            let frame = WidgetGridGeometry(width: 384, minimumCell: 184).size(for: size)
            for chinese in [false, true] {
                for model in try states(size, chinese: chinese) {
                    let panel = WidgetFace(model: model, open: { actions += 1 }) {
                        Button("Details", systemImage: "info.circle") { actions += 1 }
                        Button("Reload", systemImage: "arrow.clockwise") { actions += 1 }
                    }
                    .frame(width: frame.width, height: frame.height)
                    .environment(\.colorScheme, chinese ? .dark : .light)
                    let renderer = ImageRenderer(content: panel)
                    renderer.scale = 1
                    let image = try #require(renderer.cgImage)
                    #expect(image.width == (size == .small ? 184 : 384))
                    #expect(image.height == (size == .large ? 384 : 184))
                }
            }
        }
        #expect(actions == 0)
    }
}

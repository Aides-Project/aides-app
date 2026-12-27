import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentLogWidgetFaceTests {
    @Test func authorizedSummaryAndRevocationAtEverySize() async throws {
        try await verify(render: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func renderLiveStatesAtGridDimensions() async throws {
        try await verify(render: true)
    }

    private func verify(render: Bool) async throws {
        func checkFrame(_ model: WidgetFaceModel) throws {
            guard render else { return }
            let frame = WidgetGridGeometry(width: 384).size(for: model.size)
            let panel = WidgetFace(model: model) {
                Button("Source details", systemImage: "info.circle") { Issue.record("Unexpected source opening") }
                    .buttonStyle(DesktopIconButtonStyle())
                Button("Reload", systemImage: "arrow.clockwise") { Issue.record("Unexpected reload") }
            }
            .frame(width: frame.width, height: frame.height)
            let renderer = ImageRenderer(content: panel)
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            #expect(image.width == Int(frame.width) && image.height == Int(frame.height))
        }

        let f = LogFixture()
        f.kind = "widget"
        f.window = 37
        f.page = f.page.updating("actions", nil).updating("dataSources", .array([
            .object(["id": .string("counts"), "operation": .string("summary")])
        ]))
        await f.client.refresh()
        let reader = ComponentLogReader()
        let active = try #require(f.session)
        let copy = ComponentCopy(tables: [:], preferences: ["en"])
        func face(_ size: WidgetGridSize, _ session: ComponentLogSession?, connected: Bool = true,
                  prompt: String? = nil, unbound: Bool = false) -> WidgetFaceModel {
            ComponentLogPanel.widgetFace(title: "Build", size: size, presentation: nil, messages: copy,
                binding: unbound ? f.binding.updating("connector", nil) : f.binding,
                reader: reader, active: session, connected: connected, consentHost: prompt)
        }
        let paired = ComponentLogSession(client: f.client, binding: f.binding, visible: true, localHost: false)
        #expect(paired == nil)
        reader.reset(active)
        for size in WidgetGridSize.allCases {
            #expect(face(size, active).state == .loading)
            #expect(face(size, paired, prompt: "Test Mac").state == .setup)
        }
        #expect(f.requests.isEmpty)
        f.reply = { _ in
            LogFixture.ok(.object(["items": .array([.object([
                "errors": .number(0), "asOf": .string("2026-12-01T14:23:00Z"),
                "message": .string("private"), "reference": .string("private")
            ])])]))
        }
        await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
        for size in WidgetGridSize.allCases {
            let model = face(size, active)
            try checkFrame(model)
            #expect(model.title == "Build" && model.size == size && model.state == .normal)
            #expect(model.rows.first?.value == "0")
            #expect(model.rows.count == (size == .small ? 1 : 3))
            #expect(model.accessibilityLabel.contains("14:23"))
            #expect(!model.accessibilityLabel.contains("private"))
            if size != .small { #expect(model.rows.last?.value == "37") }
            let hidden = [
                (face(size, nil), WidgetFaceState.denied),
                (face(size, active, connected: false), .offline),
                (face(size, nil, prompt: "Test Mac"), .setup),
                (face(size, nil, unbound: true), .empty)
            ]
            for (result, state) in hidden {
                try checkFrame(result)
                #expect(result.state == state && result.rows.isEmpty)
                #expect(!result.accessibilityLabel.contains("14:23"))
            }
        }
        #expect(f.requests.count == 1)
        f.reply = { _ in LogFixture.ok(.object(["items": .array([])])) }
        reader.reset(active)
        await reader.run(reader.ticket, client: f.client, binding: f.binding, current: { f.session })
        for size in WidgetGridSize.allCases {
            let result = face(size, active)
            try checkFrame(result)
            #expect(result.state == .error && result.rows.isEmpty)
        }
        #expect(f.requests.count == 2)
    }
}

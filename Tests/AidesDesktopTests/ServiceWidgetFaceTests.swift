import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ServiceWidgetFaceTests {
    typealias JSON = ComponentJSON

    private func snapshot(_ layout: [JSON], response: JSON?, failures: [String] = []) throws -> ServiceWidgetSession.Snapshot {
        let page = try ComponentPage(.object([
            "title": .string("Account"),
            "emptyState": .string("No matching items"),
            "dataSources": .array([.object(["id": .string("status"), "operation": .string("status")])]),
            "layout": .array(layout)
        ]))
        return .init(page: page, fields: .object([:]), data: response.map { ["status": $0] } ?? [:], failures: failures)
    }

    private func field(_ type: String, _ keys: String...) -> JSON {
        .object(["type": .string(type), "source": .string("status"), "fields": .array(keys.map(JSON.string))])
    }

    private func states(_ size: WidgetGridSize) throws -> [WidgetFaceModel] {
        let face = ServiceWidgetFace(title: "Work 工作", size: size, presentation: nil)
        let layout = [field("list", "title", "due")]
        let items = (1...8).map { index in
            JSON.object(["title": .string("Task \(index)"), "due": .string("Today"), "token": .string("PRIVATE")])
        }
        let live = try snapshot(layout, response: .object(["items": .array(items)]))
        let empty = try snapshot(layout, response: .object(["items": .array([])]))
        let error = try snapshot(layout, response: nil, failures: ["Read failed"])
        return [face.project(live, kind: .service), face.project(empty, kind: .service),
                face.project(error, kind: .service), face.blocked(.denied)]
    }

    @Test(arguments: WidgetGridSize.allCases)
    func authorizedRowsAndUnavailableStates(_ size: WidgetGridSize) throws {
        let models = try states(size)
        #expect(models.map(\.state) == [.normal, .empty, .error, .denied])
        #expect(models[0].rows.count == WidgetPresentation.rowLimit(for: size))
        #expect(models[0].rows.first?.title == "Task 1")
        #expect(models[1].message == "No matching items")
        #expect(models[2].message == "Read failed")
        #expect(models.allSatisfy { $0.size == size && !$0.accessibilityLabel.contains("PRIVATE") })
        #expect(models.dropFirst().allSatisfy { $0.rows.isEmpty && $0.trend.isEmpty && $0.message != nil })
        let face = ServiceWidgetFace(title: "Work", size: size, presentation: nil)
        #expect(face.blocked(.account(.expired)).state == .expired)
        #expect(face.blocked(.account(.paused)).state == .setup)
        #expect(face.blocked(.offline).state == .offline)
        #expect(face.blocked(.hidden).state == .loading)
    }

    @Test(arguments: WidgetGridSize.allCases)
    func localReceiverAndVisibleCounts(_ size: WidgetGridSize) throws {
        let face = ServiceWidgetFace(title: "Bot", size: size, presentation: nil)
        let bot = try snapshot([field("text", "status"), field("stat", "pending")],
                               response: .object(["status": .string("offline"), "pending": .number(3)]))
        let received = face.project(bot, kind: .botStatus)
        #expect(received.state == .normal && received.message == nil)
        #expect(received.accessibilityLabel.contains("offline"))
        #expect(received.accessibilityLabel.contains("3"))
        #expect(received.rows.first?.value == (size == .small ? "offline" : "3"))
        let count = try snapshot([field("stat", "count")],
                                 response: .object(["items": .array([]), "count": .number(0), "status": .string("ok")]))
        #expect(face.project(count, kind: .service).rows.first?.value == "0")
        let partial = try snapshot([field("stat", "count")],
                                   response: .object(["status": .string("partial"), "count": .number(1)]))
        let model = face.project(partial, kind: .service)
        #expect(model.message == ExternalServiceState.partial.message)
        #expect(model.rows.first?.value == "1")
        for (code, expected) in [("denied", WidgetFaceState.denied), ("expired", .expired), ("offline", .offline)] {
            let rejected = try snapshot([field("stat", "count")],
                                        response: .object(["status": .string(code), "count": .number(42)]))
            let card = face.project(rejected, kind: .service)
            #expect(card.state == expected && card.rows.isEmpty)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func framesForAllSizesAndStates() throws {
        for size in WidgetGridSize.allCases {
            let frame = WidgetGridGeometry(width: 384, minimumCell: 184).size(for: size)
            for model in try states(size) {
                let card = WidgetFace(model: model, open: nil) {
                    Image(systemName: "info.circle").frame(width: 32, height: 32)
                    Image(systemName: "arrow.clockwise").frame(width: 20, height: 24)
                }.frame(width: frame.width, height: frame.height)
                let renderer = ImageRenderer(content: card)
                renderer.scale = 1
                let image = try #require(renderer.cgImage)
                #expect(image.width == (size == .small ? 184 : 384))
                #expect(image.height == (size == .large ? 384 : 184))
            }
        }
    }
}

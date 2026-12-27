import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ArtWidgetFaceTests {
    private func fixture() throws -> (ComponentPage, ComponentJSON) {
        let source = #"""
        {"presentationVersion":2,"title":"Saved works","target":"met",
         "emptyState":"No saved works","errorState":"Cannot read saved works",
         "dataSources":[{"id":"saved","operation":"saved",
         "input":{"limit":20,"offset":0,"sort":"fetched","descending":true}}],
         "layout":[{"type":"text","text":"Check image rights before reuse."},
         {"type":"list","source":"saved",
         "fields":["title","objectID","fetched","revision","permalink","citation"],
         "columns":{"objectID":{"label":"Object ID"},"fetched":{"label":"Retrieved","format":"dateTime","timeZone":"local"}}}]}
        """#
        let page = try ComponentPage(JSONDecoder().decode(ComponentJSON.self, from: Data(source.utf8)))
        let work = ComponentJSON.object([
            "title": .string("Morning landscape 山水图"), "source": .string("met"), "objectID": .string("23980"),
            "fetched": .string("2026-05-18T12:00:00.001Z"), "citation": .string("detail-only"),
            "permalink": .string("https://museum.invalid/detail-only"), "internal": .string("private")
        ])
        return (page, work)
    }

    @Test func onlyCurrentSavedFieldsReachTheFace() throws {
        let (page, work) = try fixture()
        #expect(ArtWidget.accepts(page.content))
        for size in WidgetGridSize.allCases {
            func face(_ row: ComponentJSON) -> WidgetFaceModel {
                ArtWidgetContent.face(page: page, title: "My works", size: size, presentation: nil, work: row)
            }
            let model = face(work)
            #expect(model.size == size && model.title == "My works")
            #expect(model.state == .normal && model.rows.count == 1)
            let row = try #require(model.rows.first)
            #expect(row.title == "Morning landscape 山水图")
            #expect(row.detail == "Object ID 23980" && !row.value.isEmpty)
            #expect(!model.accessibilityLabel.contains("detail-only"))
            #expect(!model.accessibilityLabel.contains("private"))
            #expect(face(work.updating("fetched", .object(["bad": .string("private")]))).rows.first?.value == "Object ID 23980")
            let invalid = face(work.updating("source", .string("other")))
            #expect(invalid.state == .error && invalid.rows.isEmpty)
            #expect(invalid.message == page.errorMessage)
            for state in [WidgetFaceState.empty, .error, .denied] {
                let status = WidgetFaceModel(title: page.title, size: size, state: state, rows: model.rows)
                #expect(status.rows.isEmpty && status.message != nil)
                #expect(!status.accessibilityLabel.contains("23980"))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func dashboardContentFitsEveryFootprintAndState() throws {
        let (page, work) = try fixture()
        let geometry = WidgetGridGeometry(width: 384)
        for size in WidgetGridSize.allCases {
            let frame = geometry.size(for: size)
            for state in [WidgetFaceState.normal, .empty, .error, .denied] {
                for ui in [13, 20] {
                    let content = Group {
                        if state == .normal {
                            ArtWidgetContent(page: page, rows: [work, work.updating("objectID", .string("23981"))])
                        } else {
                            // ComponentPanel gates these states before constructing the live card.
                            WidgetFaceContent(model: .init(title: page.title, size: size, state: state))
                        }
                    }
                    .environment(\.dashboardWidgetSize, size)
                    .environment(\.desktopTypography, DesktopTypography(ui: ui))
                    .frame(width: frame.width - 28, height: frame.height - 60)
                    let renderer = ImageRenderer(content: content)
                    renderer.scale = 1
                    let image = try #require(renderer.cgImage)
                    #expect(image.width == Int(frame.width - 28))
                    #expect(image.height == Int(frame.height - 60))
                }
            }
        }
    }
}

import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct HubSpotWidgetFaceTests {
    private func copy(_ code: String) -> ComponentCopy {
        ComponentCopy(tables: [code: .object(["tile.empty": .string("Login \(code)")])], preferences: [code])
    }

    @Test func sizesAndStatesUseOnlyTheCurrentReceipt() async throws {
        let host = HubSpotTileTests.Host()
        await host.read()
        let grant = try #require(host.access)
        let deadline = try #require(host.session.deadline)
        let geometry = WidgetGridGeometry(width: 384)
        let empty = HubSpotTileSession()
        let failure = HubSpotTileTests.Host()
        failure.operation = "other"
        await failure.read()
        let failureGrant = try #require(failure.access)
        for size in WidgetGridSize.allCases {
            let labels = [
                ("en", "At least 3 due", "Portal #123", size == .small ? "Hides at" : "Hidden at",
                 "Count expired. Refresh in HubSpot."),
                ("zh-Hans", "至少 3 项到期", "门户 #123", size == .small ? "隐藏" : "隐藏于",
                 "数量已过期，请在 HubSpot 刷新。")
            ]
            for (code, due, portal, hidden, expiry) in labels {
                func project(_ session: HubSpotTileSession, _ access: HubSpotTileAccess?,
                             online: Bool = true, active: Bool = true, expired: Bool = false,
                             unavailable: Bool = false, now: Date = .now) -> WidgetFaceModel {
                    HubSpotTile.widgetFace(title: "CRM", size: size, presentation: nil, copy: copy(code),
                                           online: online, active: active, grant: access,
                                           session: session, expired: expired, unavailable: unavailable, now: now)
                }
                let normal = project(host.session, grant)
                #expect(normal.rows.first?.value == due)
                #expect(normal.rows.first?.title == portal)
                #expect(normal.rows.count == (size == .small ? 1 : 3))
                #expect(normal.accessibilityLabel.contains(hidden))
                let cases: [(WidgetFaceModel, WidgetFaceState)] = [
                    (normal, .normal), (project(empty, grant), .empty), (project(failure.session, failureGrant), .error),
                    (project(host.session, nil), .denied), (project(host.session, grant, online: false), .offline),
                    (project(host.session, grant, active: false), .loading),
                    (project(host.session, grant, unavailable: true), .setup),
                    (project(host.session, grant, now: deadline), .expired),
                    (project(empty, grant, expired: true), .expired)
                ]
                for (model, state) in cases {
                    #expect(model.size == size && model.title == "CRM" && model.state == state)
                    if state == .expired { #expect(model.message == expiry) }
                    if state != .normal {
                        #expect(model.rows.isEmpty && model.trend.isEmpty && model.message != nil)
                        #expect(!model.accessibilityLabel.contains("#123"))
                    }
                    if ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1" {
                        let frame = geometry.size(for: size)
                        let view = WidgetFace(model: model, open: { Issue.record("Unexpected navigation") }) {
                            Button("Source", systemImage: "info.circle") { Issue.record("Unexpected source action") }
                        }.frame(width: frame.width, height: frame.height)
                        let renderer = ImageRenderer(content: view)
                        renderer.scale = 1
                        let image = try #require(renderer.cgImage)
                        #expect(image.width == Int(frame.width) && image.height == Int(frame.height))
                    }
                }
            }
        }
        #expect(host.requests == ["page", "invoke"])
        #expect(failure.requests == ["page"])
        #expect(host.session.deadline == deadline)
    }

    @Test func presentationLimitsNeverSubstituteSampleOrStaleCounts() async throws {
        let host = HubSpotTileTests.Host()
        host.status = "ok"
        await host.read()
        let template = try JSONDecoder().decode(ComponentJSON.self, from: Data("""
        {"size":"medium","widgetPresentation":{"version":1,"sample":{"rows":[
          {"title":"@l10n:sample.title","value":"@l10n:sample.value"}]},
          "variants":{"small":{"maxRows":1},"medium":{"maxRows":1},"large":{"maxRows":1}}}}
        """.utf8))
        let presentation = try #require(try WidgetPresentation.parse(template))
        func project(_ size: WidgetGridSize) -> WidgetFaceModel {
            HubSpotTile.widgetFace(title: "CRM", size: size, presentation: presentation, copy: copy("en"),
                                   online: true, active: true, grant: host.access, session: host.session,
                                   expired: false, unavailable: false)
        }
        for size in WidgetGridSize.allCases {
            let normal = project(size)
            #expect(normal.rows.map(\.value) == ["3 due"])
            #expect(normal.accessibilityLabel.contains("Hides at"))
            #expect(!normal.accessibilityLabel.contains("sample."))
        }
        host.connection += 1
        for size in WidgetGridSize.allCases {
            #expect(project(size).rows.isEmpty)
        }
        host.status = "login"
        await host.read()
        for size in WidgetGridSize.allCases {
            let login = project(size)
            #expect(login.state == .setup && login.message == "Login en" && login.rows.isEmpty)
        }
        #expect(host.requests == ["page", "invoke", "page", "invoke"])
    }
}

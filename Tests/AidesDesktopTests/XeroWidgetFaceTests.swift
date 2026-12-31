import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct XeroWidgetFaceTests {
    typealias Host = XeroTileFocusTests.Host

    private func projection(_ host: Host) -> XeroTileFace {
        XeroTileFace(online: host.online, foreground: host.active && host.visible,
                     grant: host.access, session: host.session)
    }

    @Test func manualWeekAtEverySize() async throws {
        let host = Host()
        await host.client.refresh(force: true)
        let idle = projection(host)
        #expect(host.calls.isEmpty)
        await host.read()
        let zero = projection(host)
        #expect(zero.week?.count == 0)
        host.response = host.response.updating("status", .string("partial"))
            .updating("count", nil).updating("items", .array([]))
        await host.read()
        let partial = projection(host)
        #expect(partial.week != nil && partial.week?.count == nil)
        #expect(host.stage())
        host.allowed = false
        await host.client.refresh(force: true)
        let denied = projection(host)
        #expect(denied.week == nil && !host.stage())

        let cases: [(XeroTileFace, WidgetFaceState)] = [
            (zero, .normal), (idle, .empty), (partial, .error), (denied, .denied)
        ]
        for size in WidgetGridSize.allCases {
            for language in [AppLanguage.english, .simplifiedChinese] {
                for (face, expected) in cases {
                    let model = face.model(title: "Alias", size: size, presentation: nil,
                                           language: language, missingView: false)
                    #expect(model.state == expected && model.title == "Alias" && model.size == size)
                    #expect(!model.accessibilityLabel.contains(host.tenant))
                    switch expected {
                    case .normal:
                        #expect(model.rows.first?.value == 0.formatted(.number.locale(L10n.locale)))
                        try #require(model.rows.count == (size == .small ? 1 : size == .medium ? 3 : 4))
                        if size != .small {
                            #expect(model.rows[1].value == "2025-12-29 – 2026-01-04")
                            #expect(model.rows[2].value == "2026-01-04 23:59:59 UTC")
                        }
                    case .empty:
                        #expect(model.rows.isEmpty && model.accessibilityLabel.contains(String(host.tenant.suffix(8))))
                    case .error:
                        #expect(model.rows.isEmpty && model.accessibilityLabel.contains(language == .simplifiedChinese ? "笔数未知" : "Count unknown"))
                    default:
                        #expect(model.rows.isEmpty && !model.accessibilityLabel.contains(String(host.tenant.suffix(8))))
                    }
                    if ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1" {
                        try render(model, canOpen: face.week != nil, language: language)
                    }
                }
            }
        }
        #expect(host.calls == ["page", "invoke", "page", "invoke"])
    }

    @Test func leaseAndRowLimitsNeverSubstituteSamples() async throws {
        let template = try JSONDecoder().decode(ComponentJSON.self, from: Data("""
        {"size":"medium","widgetPresentation":{"version":1,"sample":{"rows":[
          {"title":"@l10n:sample.title","value":"@l10n:sample.value"}]},
          "variants":{"small":{"maxRows":1},"medium":{"maxRows":1},"large":{"maxRows":1}}}}
        """.utf8))
        let presentation = try #require(try WidgetPresentation.parse(template))
        let host = Host()
        host.response = host.response.updating("count", .number(17))
            .updating("items", .array([.object(["count": .number(17)])]))
        await host.read()
        let normal = projection(host)
        host.active = false
        let hidden = projection(host)
        host.active = true
        host.online = false
        let offline = projection(host)
        host.online = true
        host.connection += 1
        let stale = projection(host)
        let deadline = try #require(host.session.deadline)
        host.session.expire(at: deadline)
        let expired = projection(host)
        for size in WidgetGridSize.allCases {
            let live = normal.model(title: "Bills", size: size, presentation: presentation,
                                    language: .english, missingView: true)
            #expect(live.rows.map(\.value) == [17.formatted(.number.locale(L10n.locale))])
            #expect(live.message != nil)
            let blocked: [(XeroTileFace, WidgetFaceState)] = [
                (hidden, .loading), (offline, .offline), (stale, .empty), (expired, .expired)
            ]
            for (face, state) in blocked {
                let model = face.model(title: "Bills", size: size, presentation: presentation,
                                       language: .english, missingView: false)
                #expect(face.week == nil && model.state == state && model.rows.isEmpty)
                #expect(!model.accessibilityLabel.contains("sample."))
            }
        }
        #expect(host.calls == ["page", "invoke"])
    }

    private func render(_ model: WidgetFaceModel, canOpen: Bool, language: AppLanguage) throws {
        let frame = WidgetGridGeometry(width: 384).size(for: model.size)
        let open: (() -> Void)? = canOpen ? { _ = Issue.record("Unexpected navigation") } : nil
        let card = WidgetFace(model: model, open: open) {
            Button("Details", systemImage: "info.circle") { Issue.record("Unexpected details") }
            if model.state != .denied {
                Button(L10n.text("Check", id: "xero.tile.check", language: language)) { Issue.record("Unexpected read") }
            }
        }.frame(width: frame.width, height: frame.height)
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content: card.environment(\.colorScheme, scheme))
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            #expect(image.width == Int(frame.width) && image.height == Int(frame.height))
        }
    }
}

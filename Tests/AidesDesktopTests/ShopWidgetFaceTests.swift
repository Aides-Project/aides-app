import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ShopWidgetFaceTests {
    private typealias Host = ShopTileFocusTests.Host

    private func models(_ host: Host, size: WidgetGridSize, language: AppLanguage) throws -> [WidgetFaceModel] {
        let face = ShopWidgetFace(title:"Stock", size:size, presentation:nil, language: language)
        let grant = try #require(host.access)
        let data = try #require(host.session.snapshot?.data["low"])
        let empty = data.updating("items",.array([])).updating("status",.string("empty"))
        return [
            face.model(online:true,foreground:true,configured:true,grant:grant,session:host.session,checking:false),
            face.result(empty,filter:grant.filter),
            face.result(data.updating("location",.string("999")),filter:grant.filter),
            face.model(online:true,foreground:true,configured:true,grant:nil,session:host.session,checking:false)
        ]
    }

    @Test func firstPageIsManualAndBoundToCurrentScope() async throws {
        let host = Host()
        await host.client.refresh(force:true)
        let grant = try #require(host.access)
        let face = ShopWidgetFace(title:"Stock",size:.small,presentation:nil,language: .english)
        let idle = face.model(online:true,foreground:true,configured:true,grant:grant,session:host.session,checking:false)
        #expect(idle.message?.contains(host.shop) == true)
        #expect(idle.message?.contains("#10") == true)
        #expect(host.actions.isEmpty)
        await host.read()
        for size in WidgetGridSize.allCases {
            for language in [AppLanguage.english, .simplifiedChinese] {
                let cases = try models(host,size:size,language: language)
                #expect(cases.map(\.state) == [.normal,.empty,.error,.denied])
                #expect(cases.allSatisfy { $0.size == size && $0.title == "Stock" && $0.trend.isEmpty })
                let normal = cases[0]
                #expect(normal.rows.count == (size == .small ? 1 : 2))
                #expect(normal.rows.first?.title.contains(language == .simplifiedChinese ? "第 1 页" : "Page 1") == true)
                #expect(normal.rows.first?.title.contains("-1") == true)
                #expect(normal.rows.first?.value == (language == .simplifiedChinese ? "低库存 1 项" : "1 low"))
                #expect(normal.rows.first?.detail?.contains("West") == true)
                if size != .small {
                    #expect(normal.rows.last?.value == (language == .simplifiedChinese ? "-2 件" : "-2 units"))
                    #expect(normal.rows.last?.title == "Blue")
                    #expect(normal.rows.last?.detail == "#30")
                }
                for state in cases.dropFirst() {
                    #expect(state.rows.isEmpty && state.message != nil)
                    #expect(!state.accessibilityLabel.contains("West"))
                    #expect(!state.accessibilityLabel.contains("Blue"))
                    #expect(!state.accessibilityLabel.contains(host.shop))
                }
            }
        }
        #expect(host.actions == ["page","invoke"])
    }

    @Test func localizingInventoryDoesNotReinterpretIdentifiersOrReadAgain() async throws {
        let host = Host()
        await host.read()
        let data = try #require(host.session.snapshot?.data["low"])
        let item = try #require(data.items("items").first)
        let filter = try #require(ShopTileFilter(host.settings.updating("threshold", .number(3))))
        let name = "West [[2]]"
        let sku = "18446744073709551615"
        let sample = data.updating("threshold", .number(3)).updating("warehouse", .string(name))
        for (count, units) in [(1, "1 unit"), (2, "2 units"), (-2, "-2 units")] {
            let row = item.updating("id", .string(sku)).updating("available", .number(Double(count)))
            let result = sample.updating("items", .array([row]))
            for language in [AppLanguage.english, .simplifiedChinese] {
                let face = ShopWidgetFace(title: "Stock", size: .medium, presentation: nil, language: language)
                let model = face.result(result, filter: filter)
                #expect(model.rows.first?.detail?.contains(name) == true)
                #expect(model.rows.last?.detail == "#\(sku)")
                #expect(model.rows.last?.value == (language == .english ? units : "\(count) 件"))
            }
        }
        #expect(host.actions == ["page", "invoke"])
    }

    @Test func partialCoverageAndRowLimitsNeverPresentSampleValues() async throws {
        let host = Host()
        await host.read()
        let grant = try #require(host.access)
        let data = try #require(host.session.snapshot?.data["low"])
        let variant = try #require(data.items("items").first)
        let variants = (1...7).map { variant.updating("id",.string(String($0))) }
        let partial = data.updating("items",.array(variants)).updating("checked",.number(7))
            .updating("next",.number(2)).updating("status",.string("partial"))
        let declaration = ComponentJSON.object([
            "size":.string("medium"),
            "widgetPresentation":.object([
                "version":.number(1),
                "variants":.object(["small":.object(["maxRows":.number(1)]),
                                    "medium":.object(["maxRows":.number(2)]),
                                    "large":.object(["maxRows":.number(4)])]),
                "sample":.object(["rows":.array([.object(["title":.string("@l10n:example.stock"),
                                                          "value":.string("@l10n:example.value")])])])
            ])
        ])
        let presentation = try #require(try WidgetPresentation.parse(declaration))
        for size in WidgetGridSize.allCases {
            let face = ShopWidgetFace(title:"Stock",size:size,presentation:presentation,language: .english)
            let projection = face.result(partial,filter:grant.filter)
            #expect(projection.rows.count == presentation.maxRows(for:size))
            #expect(projection.rows.first?.value == "7 low")
            #expect(!projection.accessibilityLabel.contains("example"))
            #expect(projection.message == "Partial results")
            let empty = face.result(partial.updating("items",.array([])),filter:grant.filter)
            #expect(empty.rows.isEmpty && empty.state == .empty)
            #expect(empty.accessibilityLabel.contains("Partial results"))
            #expect(empty.accessibilityLabel.contains("page 1"))
        }
        #expect(host.actions == ["page","invoke"])
    }

    @Test func inactiveOfflineExpiredAndChangedGrantSuppressPreviousRows() async throws {
        let host = Host()
        await host.read()
        let face = ShopWidgetFace(title:"Stock",size:.large,presentation:nil,language: .english)
        func current(online: Bool = true, foreground: Bool = true, configured: Bool = true,
                     checking: Bool = false) -> WidgetFaceModel {
            face.model(online:online,foreground:foreground,configured:configured,
                       grant:host.access,session:host.session,checking:checking)
        }
        #expect(current().state == .normal)
        let blocked = [current(online:false),current(foreground:false),current(configured:false),current(checking:true)]
        #expect(blocked.map(\.state) == [.offline,.loading,.setup,.loading])
        #expect(blocked.allSatisfy { $0.rows.isEmpty && !$0.accessibilityLabel.contains("West") })
        host.connection += 1
        #expect(current().state == .expired)
        #expect(current().rows.isEmpty)
        let deadline = try #require(host.session.deadline)
        host.session.expire(at:deadline)
        #expect(current().state == .expired)
        #expect(host.actions == ["page","invoke"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_FACE_RENDER"] == "1"))
    func renderThreeSizesAndFourStatesDoesNotReadAgain() async throws {
        let host = Host()
        await host.read()
        var actions = 0
        for size in WidgetGridSize.allCases {
            let frame = WidgetGridGeometry(width:384).size(for:size)
            for language in [AppLanguage.english, .simplifiedChinese] {
                for model in try models(host,size:size,language: language) {
                    for enlarged in [false,true] {
                        let view = WidgetFace(model:model,open:{ actions += 1 }) {
                            Button("Details",systemImage:"info.circle") { actions += 1 }.frame(width:20,height:24)
                            Button(language == .simplifiedChinese ? "检查" : "Check") { actions += 1 }
                        }
                        .frame(width:frame.width,height:frame.height)
                        .environment(\.desktopTypography, DesktopTypography(ui:enlarged ? 20 : 13))
                        .environment(\.colorScheme,enlarged ? .dark : .light)
                        let renderer = ImageRenderer(content:view)
                        renderer.scale = 1
                        let image = try #require(renderer.cgImage)
                        #expect(image.width == Int(frame.width) && image.height == Int(frame.height))
                    }
                }
            }
        }
        #expect(actions == 0)
        #expect(host.actions == ["page","invoke"])
    }
}

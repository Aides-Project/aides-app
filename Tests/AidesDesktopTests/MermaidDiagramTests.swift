import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct MermaidDiagramTests {
    static let flow = """
    flowchart TD
        subgraph approval[审核阶段]
        A(收到请求) --> B{是否已经获得工作区资料的读取授权并核验发起设备仍然有效？}
        B -->|是| C[读取]
        B -- 否 --> D[提示用户复核]
        end
        C -.-> E((结束))
        D --> A
    """
    static let sequence = """
    sequenceDiagram
        actor A as 发起人
        box 工作区
        participant B as App Server
        participant C as 只读存储
        end
        A->>B: 请查询已确认的方案
        loop 每个允许读取的分区
        B->>C: 请求
        C-->>B: 返回记录
        end
        B->>B: 核验
        B-->>A: 已完成
    """
    static let architecture = """
    architecture-beta
        group api(cloud)[API]
        service db(database)[Database] in api
        service disk1(disk)[Storage] in api
        service disk2(disk)[Storage] in api
        service server(server)[Server] in api
        db:L -- R:server
        disk1:T -- B:server
        disk2:T -- B:db
    """

    @Test func readLabeledFlowWithBranchesCycleAndGroup() throws {
        let diagram = try MermaidDiagram.parse(Self.flow)
        #expect(diagram.kind == .flow)
        #expect(diagram.groups == ["审核阶段"])
        #expect(diagram.nodes.map(\.group) == [0, 0, 0, 0, nil])
        #expect(diagram.nodes[1].label.hasSuffix("仍然有效？"))
        #expect(diagram.nodes[1].shape == .decision)
        #expect(diagram.edges.map(\.label) == ["", "是", "否", "", ""])
        #expect(diagram.edges.last?.to == 0)
        #expect(diagram.edges[3].dashed)
        let chain = try MermaidDiagram.parse("graph LR;A-->B-->C")
        #expect(chain.edges.count == 2)
        #expect(chain.direction == .right)
    }

    @MainActor @Test func spokenLinksTranslateRelationsWithoutTranslatingNodeText() throws {
        let simple = try MermaidDiagram.parse("graph LR; A[Source] --> B[Zoom in] --> C[100%]")
        #expect(ChatMermaidView.accessibleDiagram(simple, language: .simplifiedChinese)
                == "流程图\nSource，然后Zoom in，然后100%")
        #expect(ChatMermaidView.accessibleDiagram(simple, language: .english)
                == "Flowchart\nSource then Zoom in then 100%")
        let graph = try MermaidDiagram.parse("architecture\nservice a[Desktop]\nservice b[Server]\na:R <--> L:b")
        #expect(ChatMermaidView.accessibleDiagram(graph, language: .english)
                .hasSuffix("Desktop connects both ways to Server"))
        #expect(ChatMermaidView.accessibleDiagram(graph, language: .simplifiedChinese)
                .hasSuffix("Desktop 双向连接 Server"))
        let sequence = try MermaidDiagram.parse(Self.sequence)
        let localized = ChatMermaidView.accessibleDiagram(sequence, language: .simplifiedChinese)
        #expect(localized.contains("工作区，App Server"))
        #expect(localized.contains("loop 每个允许读取的分区\nApp Server 指向 只读存储 请求"))
    }

    @Test func sequencePreservesOrderAndSelfCalls() throws {
        let diagram = try MermaidDiagram.parse(Self.sequence)
        #expect(diagram.kind == .sequence)
        #expect(diagram.nodes.map(\.label) == ["发起人", "App Server", "只读存储"])
        #expect(diagram.groups == ["工作区"])
        #expect(diagram.edges.count == 5)
        #expect(diagram.edges[3].from == diagram.edges[3].to)
        #expect(diagram.edges[2].dashed)
        #expect(diagram.sections == [.init(title: "loop 每个允许读取的分区", first: 1, last: 2)])
    }

    @Test func architectureUsesNamedPortsAndDeclaredServices() throws {
        let diagram = try MermaidDiagram.parse(Self.architecture)
        #expect(diagram.kind == .architecture)
        #expect(diagram.nodes.count == 4)
        #expect(diagram.nodes.first?.icon == "database")
        #expect(diagram.edges.first?.startSide == .left)
        #expect(diagram.edges.first?.endSide == .right)
        #expect(diagram.edges.last?.endArrow == false)
        let both = try MermaidDiagram.parse("architecture\nservice a[Desktop]\nservice b[Server]\na:R <--> L:b")
        #expect(both.edges.first?.startArrow == true)
        #expect(both.edges.first?.endArrow == true)
    }

    @Test func rejectUnsupportedOrActiveStatementsAtTheirLine() {
        for statement in ["A[<script>alert(1)</script>]", "click A callback", "A[https://example.invalid]",
                          "%%{init: {}}%%", "A[inline\u{202E}]", "A@{ img: x }", "A[unterminated", "A -->",
                          "A[JavaScript:foo]", "style A fill:red", "A[a]:::class"] {
            do {
                _ = try MermaidDiagram.parse("flowchart TD\nA --> B\n\(statement)")
                Issue.record("Accepted unsafe or unsupported statement")
            } catch { #expect(error.line == 3) }
        }
        for source in ["", "graph TD\nsubgraph missing\nA", "architecture-beta\nservice a in unknown",
                       "architecture-beta\na:R -- L:b", "sequenceDiagram\nA->>B: ok\nloop missing",
                       "flowchart LR\nA[\(String(repeating: "x", count: 129))]",
                       String(repeating: "\n", count: 300), String(repeating: "x", count: 16_385),
                       "graph LR\n" + (0...36).map { "n\($0)" }.joined(separator: "\n"),
                       "graph LR\n" + String(repeating: "A-->B\n", count: 65)] {
            #expect(throws: MermaidDiagram.Failure.self) { try MermaidDiagram.parse(source) }
        }
    }
}

extension MermaidDiagramTests {
    @Test @MainActor func exportAllThreeDiagramsAsBoundedImages() throws {
        for (name, source) in [("architecture", Self.architecture), ("sequence", Self.sequence), ("flow", Self.flow)] {
            let diagram = try MermaidDiagram.parse(source)
            let layout = MermaidLayout(diagram)
            #expect(layout.nodes.count == diagram.nodes.count)
            #expect(layout.links.count >= diagram.edges.count)
            #expect(!layout.groups.isEmpty)
            for (i, node) in layout.nodes.enumerated() {
                #expect(layout.nodes.dropFirst(i + 1).allSatisfy { !$0.rect.intersects(node.rect) })
            }
            for scheme in [ColorScheme.light, .dark] {
                let data = try #require(MermaidGraphic.png(layout, scheme: scheme))
                let image = try #require(NSBitmapImageRep(data: data))
                #expect((32...4096).contains(image.pixelsWide))
                #expect((32...4096).contains(image.pixelsHigh))
                if let path = ProcessInfo.processInfo.environment["AIDES_MERMAID_PREVIEWS"] {
                    try data.write(to: URL(fileURLWithPath: path).appending(path: "\(name)-\(scheme).png"),
                                   options: .withoutOverwriting)
                }
            }
        }
    }
}

extension MermaidDiagramTests {
    @Test func viewportPanZoomAndResetDoNotAffectDrawing() throws {
        let layout = MermaidLayout(try MermaidDiagram.parse(Self.flow))
        let viewport = CGSize(width: 230, height: 190)
        var camera = MermaidCamera()
        let fit = camera.pose(layout.size, viewport: viewport, font: 21)
        #expect(fit.scale * layout.size.width <= viewport.width)
        #expect(fit.scale * layout.size.height <= viewport.height)
        camera.zoom(3)
        let zoomed = camera.pose(layout.size, viewport: viewport, font: 21)
        #expect(zoomed.scale > fit.scale)
        camera.pan(CGSize(width: -2_000, height: 2_000))
        let panned = camera.pose(layout.size, viewport: viewport, font: 21)
        #expect(panned.translation.height == 0)
        #expect(panned.translation.width < zoomed.translation.width)
        #expect(panned.translation.width + panned.scale * layout.size.width >= viewport.width - 1)
        camera = MermaidCamera()
        #expect(camera.pose(layout.size, viewport: viewport, font: 21).translation == fit.translation)
    }
}

extension MermaidDiagramTests {
    static let reading = """
    flowchart LR
      A[每日记录] --> B[计算日均]
      B --> C[生成周报]
    """

    @Test func unambiguousPathUsesNaturalHeightAndReflowsWithArrows() throws {
        let horizontal = MermaidLayout(try MermaidDiagram.parse(Self.reading))
        #expect(horizontal.simplePath == [0, 1, 2])
        #expect((76...90).contains(horizontal.size.height))
        let wide = horizontal.forReading(width: 560, scale: 1)
        #expect(wide.nodes[0].rect.midY == wide.nodes[2].rect.midY)
        #expect(wide.links[0].points[0].x < wide.links[0].points[1].x)
        for stacked in [horizontal.forReading(width: 286, scale: 1),
                        horizontal.forReading(width: horizontal.size.width, scale: 1.25)] {
            #expect(stacked.nodes[0].rect.midX == stacked.nodes[2].rect.midX)
            #expect(stacked.nodes[0].rect.maxY < stacked.nodes[1].rect.minY)
            #expect(stacked.nodes[1].rect.maxY < stacked.nodes[2].rect.minY)
            #expect(stacked.links.allSatisfy { $0.points[0].y < $0.points[1].y && $0.endArrow })
            #expect(stacked.size.width < 286)
        }
        let reversed = MermaidLayout(try MermaidDiagram.parse("graph RL;C;B;A;B-->C;A-->B"))
        #expect(reversed.simplePath == [2, 1, 0])
        #expect(reversed.links[0].points[0].x > reversed.links[0].points[1].x)
    }

    @Test func neverReflowAmbiguousOrGroupedGraph() throws {
        for source in [Self.flow, Self.sequence, Self.architecture, "graph LR;A-->B;A-->C",
                       "graph LR;A-->B;B-->A;C", "graph LR;A-->|yes|B", "graph LR;A<-->B",
                       "graph LR;A-->B{maybe}", "graph LR;subgraph one;A-->B;end"] {
            let original = MermaidLayout(try MermaidDiagram.parse(source))
            #expect(original.simplePath == nil)
            let narrow = original.forReading(width: 80, scale: 1.5)
            #expect(narrow.nodes.map(\.rect) == original.nodes.map(\.rect))
            #expect(narrow.links.map(\.points) == original.links.map(\.points))
        }
    }

    @Test func sequencePreservesLinesWithoutArrowheadsAndMessageOrder() throws {
        let diagram = try MermaidDiagram.parse("sequenceDiagram;A->B: first;B-->A: second;A->>A: third;A-->>B: last")
        let messages = MermaidLayout(diagram).links.filter { $0.label != nil }
        #expect(messages.map(\.endArrow) == [false, false, true, true])
        #expect(messages.map(\.dashed) == [false, true, false, true])
        #expect(messages.compactMap { $0.label?.text } == ["first", "second", "third", "last"])
        #expect(messages.map(\.center.y) == messages.map(\.center.y).sorted())
        #expect(messages[2].points.count == 4)
    }

    @Test func architectureLinksApproachDeclaredPortsEvenWhenFacingAway() throws {
        let source = "architecture;service a[A];service b[B];a:R --> L:b;a:L <--> R:b;a:T --> T:a"
        let layout = MermaidLayout(try MermaidDiagram.parse(source))
        let a = layout.nodes[0].rect, b = layout.nodes[1].rect
        let points = layout.links[1].points
        #expect(points.first == CGPoint(x: a.minX, y: a.midY))
        #expect(points.last == CGPoint(x: b.maxX, y: b.midY))
        #expect(points[1].x < a.minX)
        #expect(points[points.count - 2].x > b.maxX)
        #expect(layout.links[2].points.contains { $0.x != a.midX })
    }
}

extension MermaidDiagramTests {
    @Test func englishReadingNodesWrapAtWordBoundariesBeforeStacking() throws {
        let title = "Compute mean and population deviation"
        let diagram = try MermaidDiagram.parse("""
        flowchart LR
        A[Check dates] --> B[Group minutes by day] --> C[\(title)] --> D[Weekly report]
        """)
        let full = MermaidLayout(diagram)
        let narrow = full.forReading(width: 286, scale: 1.3)
        for layout in [full, narrow] {
            let lines = layout.nodes[2].title.text.components(separatedBy: "\n")
            #expect(lines.count > 1)
            #expect(lines.joined(separator: " ") == title)
            #expect(lines.allSatisfy { $0 == $0.trimmingCharacters(in: .whitespaces) })
            #expect(layout.diagram.nodes[2].label == title)
        }
        #expect(narrow.size.width <= 286)
        #expect(narrow.nodes[2].rect.maxY < narrow.nodes[3].rect.minY)
    }

    @Test func chineseReadingNodesKeepPunctuationAndMixedWordsIntact() throws {
        let title = "请先核对日期，再计算每日平均值和总体标准差。"
        let diagram = try MermaidDiagram.parse("flowchart LR;A[每日记录]-->B[\(title)]-->C[生成周报]")
        let layout = MermaidLayout(diagram).forReading(width: 286, scale: 1.3)
        let lines = layout.nodes[1].title.text.components(separatedBy: "\n")
        #expect(lines.count > 1)
        #expect(lines.joined() == title)
        #expect(lines.allSatisfy { !$0.hasPrefix("，") && !$0.hasPrefix("。") })
        #expect(layout.nodes[0].rect.maxY < layout.nodes[1].rect.minY)
        #expect(layout.nodes[1].rect.maxY < layout.nodes[2].rect.minY)
        let mixed = MermaidLayout.Label("来自 Aides 的 population deviation", width: 100)
        #expect(mixed.text.contains("population"))
    }

    @Test func oversizedWordsStillWrapWithoutDroppingOrSplittingClusters() {
        for title in [String(repeating: "Y", count: 128), String(repeating: "e\u{301}", count: 96),
                      String(repeating: "👨‍👩‍👦", count: 12)] {
            let label = MermaidLayout.Label(title, width: 100)
            let lines = label.text.components(separatedBy: "\n")
            #expect(lines.count > 1)
            #expect(lines.joined().utf8.elementsEqual(title.utf8))
            #expect(lines.flatMap { Array($0) } == Array(title))
            #expect(label.size.width <= 106)
            #expect(label.size.height == CGFloat(lines.count) * (label.font + 6))
        }
        let narrow = MermaidLayout.Label("👨‍👩‍👦甲", width: 1)
        #expect(narrow.text == "👨‍👩‍👦\n甲")
        #expect(narrow.size.width > 6)
    }
}

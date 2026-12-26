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

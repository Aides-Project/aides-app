import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentTextLayoutTests {
    @Test func nestedInstructionsWrapInFormsButRespectWidgetHeight() throws {
        let instructions = "请在此绑定下重新选择文件，授权列出和读取。最多五件，合计不超过 8 MiB。逐件复核后，仅发送时才会传出附件。"
        let page = try ComponentPage(.object(["title": .string("Mail"), "layout": .array([
            .object(["type": .string("form"), "children": .array([
                .object(["type": .string("group"), "visibleWhen": .string("files"), "children": .array([
                    .object(["type": .string("text"), "text": .string(instructions)])
                ])])
            ])])
        ])]))
        let state = ComponentJSON.object(["files": .bool(true)])
        func height(kind: String?, limit: CGFloat) -> CGFloat {
            let binding = kind.map { ComponentJSON.object(["kind": .string($0)]) }
            let renderer = ComponentRenderer(page: page, data: [:], state: .constant(state),
                perform: { _, _ in }, navigate: { _ in }, binding: binding, preview: binding == nil)
            let host = NSHostingController(rootView: renderer.font(.system(size: 20)))
            return host.sizeThatFits(in: CGSize(width: 372, height: limit)).height
        }
        let compact: CGFloat = 105
        let full = height(kind: "view", limit: 1_000)
        #expect(full > compact)
        #expect(height(kind: "view", limit: compact) == full)
        #expect(height(kind: nil, limit: compact) == full)
        #expect(height(kind: "widget", limit: compact) <= compact)
    }

    @Test func standalonePreviewTextCanStillCompressAlongsideOtherControls() throws {
        let page = try ComponentPage(.object(["title": .string("Widget"), "layout": .array([
            .object(["type": .string("text"),
                     "text": .string("First 50 inbox messages at most. A partial count may miss matches.")])
        ])]))
        let renderer = ComponentRenderer(page: page, data: [:], state: .constant(.object([:])),
            perform: { _, _ in }, navigate: { _ in }, preview: true)
        let host = NSHostingController(rootView: renderer.font(.system(size: 20)))
        let compact = CGSize(width: 244, height: 48)
        #expect(host.sizeThatFits(in: CGSize(width: compact.width, height: 500)).height > compact.height)
        #expect(host.sizeThatFits(in: compact).height <= compact.height)
    }
}

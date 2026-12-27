import AidesCore
import SwiftUI

/// A selection identifies siblings, never an arbitrary download. Keep the
/// shortest additional display lease separate from the original file.
@MainActor
struct ChatWeeklyInputs {
    let report: ChatBlockContext
    let cover: ChatBlockContext?
    let canvas: ChatBlockContext?
    let lifetime: ChatBlockLifetime

    init?(report: ChatBlockContext, selection: ChatReportDraft.Selection) {
        guard report.isCurrent, report.message.role == .assistant,
              report.block.kind == "file", report.block.id == "weekly-report",
              report.block.artifact != nil, report.block.payload == nil, report.block.text == nil,
              selection.cover != nil || selection.plan != nil,
              (selection.canvas == nil) == (selection.plan == nil),
              let blocks = report.message.presentation?.blocks else { return nil }
        let lease = ChatBlockLifetime()
        lease.limit(to: report.lifetime.expiresAt)
        func input(_ ref: ArtifactRef) -> ChatBlockContext? {
            let candidates = blocks.filter { $0.artifact == ref }
            guard candidates.count == 1, let block = candidates.first,
                  block.payload == nil, block.text == nil else { return nil }
            let context = ChatBlockContext(workspace: report.workspace, chat: report.chat, message: report.message,
                                           block: block, scope: .init(report.workspace, report.chat, report.message, block),
                                           lifetime: lease)
            return context.isCurrent ? context : nil
        }
        let image = selection.cover.flatMap(input)
        let estimate = selection.canvas.flatMap(input)
        guard selection.cover == nil || image?.canChooseReportCover == true,
              selection.canvas == nil || (estimate?.block.kind == "canvas" && estimate?.block.id == "weekly-forecast")
        else { return nil }
        self.report = report
        cover = image
        canvas = estimate
        lifetime = lease
    }

    func matches(_ selection: ChatReportDraft.Selection) -> Bool {
        report.isCurrent && lifetime.visible && cover?.isCurrent != false && canvas?.isCurrent != false &&
        selection.cover == cover?.block.artifact && selection.canvas == canvas?.block.artifact &&
        (selection.canvas == nil) == (selection.plan == nil)
    }

    func display() async throws -> ChatGalleryImage? {
        if let canvas {
            let work = try await canvas.artifact(for: .display)
            guard work.format == .canvas, try await Self.isForecast(work.data) else { throw ServerError.invalidResponse }
        }
        if let cover {
            let image = try await ChatGalleryImage.load(cover, edge: 660)
            guard image.format == .jpeg else { throw ServerError.invalidResponse }
            return image
        }
        return nil
    }

    @concurrent private static func isForecast(_ bytes: Data) async throws -> Bool {
        try Task.checkCancellation()
        return try WeeklyCanvasPlan(document: CanvasDocument.decode(bytes, validators: .standard)) != nil
    }
}

struct ChatWeeklyReportPreview: View {
    let context: ChatBlockContext
    let report: ChatWeeklyReportFile
    let digest: String
    @Environment(\.chatReportDraft) private var draft
    @ViewState private var checked: Preview?
    @ViewState private var attempt = 0
    @ViewState private var failed = false

    // Dragging a slider doesn't need another image download or script run.
    private struct Sources: Equatable {
        let cover: ArtifactRef?
        let canvas: ArtifactRef?
        let attempt: Int
    }

    private struct Preview {
        let inputs: ChatWeeklyInputs
        let image: ChatGalleryImage?
    }

    var body: some View {
        if let draft, let selection = draft.selection(for: context) {
            let sources = Sources(cover: selection.cover, canvas: selection.canvas, attempt: attempt)
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                Text(fileLabel("Unsaved preview", "未保存预览"))
                    .desktopUIFont(.headline).accessibilityAddTraits(.isHeader)
                if let checked, checked.inputs.matches(selection) {
                    content(checked, selection: selection)
                        .task(id: checked.inputs.lifetime.expiresAt) {
                            await checked.inputs.lifetime.waitForExpiry()
                            if !Task.isCancelled, !checked.inputs.lifetime.visible { clear(); failed = true }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
                            checked.inputs.lifetime.checkClock()
                        }
                } else if failed || checked?.inputs.lifetime.visible == false {
                    Text(fileLabel("Couldn’t verify the preview. Check the connection, permissions and expiry.",
                                   "无法核验预览，请检查连接、权限和有效期。"))
                        .foregroundStyle(.secondary)
                    Button(L10n.text("Retry")) { attempt += 1 }.buttonStyle(.desktopFlat)
                } else {
                    ProgressView(fileLabel("Checking preview…", "正在核验预览…")).controlSize(.small)
                }
            }
            .textSelection(.disabled)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-weekly-preview")
            .privacySensitive()
            .task(id: sources) { await load(selection, draft: draft) }
            .onDisappear { clear() }
        }
    }

    private func content(_ preview: Preview, selection: ChatReportDraft.Selection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let image = preview.image {
                Image(image.bitmap, scale: 1, label: Text(fileLabel("Selected cover", "已选择的封面")))
                    .resizable().scaledToFit().frame(maxHeight: 160)
                    .accessibilityIdentifier("chat-weekly-preview-cover")
            }
            if let plan = selection.plan {
                ChatWeeklyCanvasTitle(plan: plan)
                ChatWeeklyCanvas(plan: plan, active: false, send: nil)
            }
            ForEach(report.paragraphs.indices, id: \.self) { index in
                Text(verbatim: report.paragraphs[index])
                    .desktopContentFont().fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func clear() {
        checked?.inputs.lifetime.invalidate()
        checked = nil
        failed = false
    }

    private func load(_ selection: ChatReportDraft.Selection, draft: ChatReportDraft) async {
        clear()
        guard let inputs = ChatWeeklyInputs(report: context, selection: selection) else { failed = true; return }
        do {
            let original = try await context.artifact(for: .display)
            guard original.format == .markdown, original.sha256 == digest else { throw ServerError.invalidResponse }
            let image = try await inputs.display()
            try Task.checkCancellation()
            guard let latest = draft.selection(for: context), inputs.matches(latest) else { throw CancellationError() }
            checked = Preview(inputs: inputs, image: image)
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}

import AidesCore
import AppKit
import SwiftUI

/// A display read creates an inert preview only. Execution, versions and
/// exports each have their own host authorization path.
struct ChatCanvasBlock: View {
    @Environment(\.desktopPalette) private var palette
    let context: ChatBlockContext
    @ViewState private var content: CanvasContent?
    @ViewState private var failed = false
    @ViewState private var attempt = UUID()
    @ViewState private var expanded = false
    @ViewState private var inlineHeight: CGFloat = 272

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let content, context.isCurrent {
                if expanded {
                    // Keep the message's exact footprint. Only one surface
                    // mounts the native renderers or holds keyboard focus.
                    Color.clear.frame(height: inlineHeight).accessibilityHidden(true)
                } else {
                    ChatCanvasSurface(context: context, content: content, expanded: $expanded)
                        .padding(12)
                        .background(palette.shade.color, in: .rect(cornerRadius: 14))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14).strokeBorder(palette.edge.color).allowsHitTesting(false)
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if height.isFinite, height > 0 { inlineHeight = height }
                        }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    context.fallback
                    if failed, context.isCurrent, context.block.artifact != nil {
                        CanvasFailureNotice(
                            message: L10n.text("Canvas preview unavailable. Retry loading, or ask for a new canvas in chat."),
                            identifier: "canvas-preview-failure"
                        )
                        Button(L10n.text("Retry loading")) { attempt = UUID() }
                            .accessibilityIdentifier("canvas-reload")
                    } else if !failed, context.isCurrent, context.block.artifact != nil {
                        ProgressView(L10n.text("Loading canvas preview…")).controlSize(.small)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.desktopFlat)
        .task(id: attempt) { await load() }
        .sheet(isPresented: $expanded) {
            if let content, context.isCurrent {
                ChatCanvasSurface(context: context.expanded, content: content, expanded: $expanded)
                    .environment(\.locale, L10n.locale)
                    .buttonStyle(.desktopFlat)
                    .padding(16)
                    .managementSheetSize()
                    .modalBackdropDismiss { expanded = false }
            }
        }
        .onChange(of: context.isCurrent) { _, current in if !current { clear() } }
        .onDisappear { clear() }
    }

    private func load() async {
        guard context.isCurrent, context.block.artifact != nil else { failed = true; return }
        failed = false
        do {
            let file = try await context.artifact(for: .display)
            guard file.format == .canvas else { failed = true; return }
            let document = try await Self.decode(file.data)
            try Task.checkCancellation()
            guard context.isCurrent else { return }
            content = CanvasContent(context: context, document: document)
        } catch {
            if !Task.isCancelled, context.isCurrent { failed = true }
        }
    }

    nonisolated private static func decode(_ bytes: Data) async throws -> CanvasDocument {
        try Task.checkCancellation()
        return try CanvasDocument.decode(bytes, validators: .standard)
    }

    private func clear() {
        expanded = false
        content?.player.stop()
        content = nil
    }
}

private struct CanvasFailureNotice: View {
    let message: String
    let identifier: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .desktopUIFont(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: message))
            .accessibilityIdentifier(identifier)
    }
}

@MainActor private struct CanvasContent {
    let player: ChatCanvasPlayer
    let scene: CanvasSceneController
    let drawing: CanvasDrawingController

    init(context: ChatBlockContext, document: CanvasDocument) {
        let scene = CanvasSceneController()
        let drawing = CanvasDrawingController()
        self.scene = scene
        self.drawing = drawing
        player = ChatCanvasPlayer(document: document, canRead: { context.isCurrent }, connect: {
            ChatCanvasSession(context: context, document: document)
        }, release: {
            scene.stop()
            drawing.stop()
        })
    }
}

private struct ChatCanvasSurface: View {
    @Environment(\.desktopPalette) private var palette
    let context: ChatBlockContext
    let content: CanvasContent
    @Binding var expanded: Bool
    @Environment(\.chatReportDraft) private var draft
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.desktopAccent) private var accent
    @Environment(\.desktopTypography) private var typography
    @ViewState private var drawingVisible = false
    @ViewState private var sceneVisible = false
    @ViewState private var measuredHeight: CGFloat = 300
    @ViewState private var compact = false
    @ViewState private var savedFile: String?
    @ViewState private var failureHeight: CGFloat = 0
    private var player: ChatCanvasPlayer { content.player }
    private var document: CanvasDocument { player.document }
    private var work: CanvasWork { document.work }
    private var weekly: Bool { context.block.id == "weekly-forecast" && player.initialPlan != nil }

    private var priorPlan: WeeklyCanvasPlan? {
        guard weekly, let choice = draft?.selection(for: context),
              choice.canvas == context.block.artifact else { return nil }
        return choice.plan
    }

    private var goals: WeeklyCanvasPlan? {
        guard weekly else { return nil }
        if !player.active && player.phase != .starting, let priorPlan { return priorPlan }
        return player.displayedGoals
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let goals {
                    ChatWeeklyCanvasTitle(plan: goals)
                } else {
                    Label(L10n.text("AI-generated interactive canvas"), systemImage: "rectangle.and.pencil.and.ellipsis")
                        .desktopUIFont(.callout, weight: .semibold)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if context.isExpanded {
                    Button(L10n.text("Done")) { expanded = false }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("canvas-close")
                } else {
                    Button { expanded = true } label: {
                        Label(L10n.text("Expand canvas"), systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(DesktopIconButtonStyle())
                    .help(L10n.text("Expand canvas"))
                    .accessibilityIdentifier("canvas-expand")
                }
            }
            if let goals {
                weeklyControls(goals)
            } else {
                general
            }
        }
        .desktopUIFont(.body)
        .onChange(of: player.revision) { _, _ in
            guard weekly, player.active, player.settled, let plan = WeeklyCanvasPlan(state: player.frame.state),
                  context.isCurrent else { return }
            draft?.selectPlan(context: context, plan: plan)
        }
        .onChange(of: player.phase) { _, phase in
            if phase == .failed, context.isCurrent {
                if weekly { draft?.clearPlan(context: context) }
                AccessibilityNotification.Announcement(failureMessage).post()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(context.isExpanded ? "canvas-expanded" : "canvas-inline")
    }

    @ViewBuilder private var general: some View {
        if !context.isExpanded { controls }
        Divider()
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if context.isExpanded { controls }
                details
                artwork.id(player.generation)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .padding(.horizontal, 4)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if height.isFinite, height > 0 { measuredHeight = min(420, ceil(height)) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: context.isExpanded ? nil : previewHeight)
        .onGeometryChange(for: Bool.self) { $0.size.width < 320 } action: { compact = $0 }
    }

    private func weeklyControls(_ plan: WeeklyCanvasPlan) -> some View {
        let generation = player.generation
        return VStack(alignment: .leading, spacing: 10) {
            ChatWeeklyCanvas(plan: plan, active: player.phase == .running) { key, value in
                guard generation == player.generation, context.isCurrent,
                      context.isExpanded == expanded else { return }
                player.send(id: key, value: value)
            }
            controls
            Text(priorPlan == nil
                 ? ccText("Based on this week’s reading. Adjusting goals won’t change the log.",
                          "按本周阅读时长试算，调整目标不会修改记录。")
                 : ccText("Unsaved preview. Your reading log and saved files haven’t changed.",
                          "未保存预览。阅读记录和已保存的文件保持不变。"))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // Keep Retry and the version button in view when the chat follows the
    // bottom of the reply. The preview can scroll within the remaining height.
    private var previewHeight: CGFloat {
        let available: CGFloat = compact ? 300 : 420
        let notice = player.phase == .failed ? failureHeight + 10 : 0
        return min(measuredHeight, max(96, available - notice))
    }

    private var failureMessage: String {
        (player.failure ?? .unavailable).guidance(for: document, archived: context.chat.archivedAt != nil)
    }

    private var details: some View {
        let snapshot = document.snapshot
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: work.title).desktopUIFont(.title3, weight: .semibold).accessibilityAddTraits(.isHeader)
            Text(verbatim: work.summary).desktopContentFont()
            if work.purpose != work.summary { Text(verbatim: work.purpose).desktopUIFont(.callout) }
            Text(verbatim: work.interaction).foregroundStyle(.secondary).desktopUIFont(.callout)
            VStack(alignment: .leading, spacing: 2) {
                Text(snapshot.basis == .example ? L10n.text("Example data") : L10n.text("Verified snapshot"))
                Text(verbatim: snapshot.scope)
                Text(snapshot.capturedAt, format: .dateTime.year().month().day().hour().minute().timeZone())
            }
            .foregroundStyle(.secondary)
            .desktopUIFont(.caption)
            .accessibilityElement(children: .combine)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var controls: some View {
        actions
        if let savedFile {
            Label(canvasLabel("Saved on this Mac", "已保存到本机") + "  " + savedFile, systemImage: "checkmark")
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .privacySensitive()
        }
        if player.phase == .failed {
            CanvasFailureNotice(message: failureMessage, identifier: "canvas-run-failure")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { failureHeight = ceil($0) }
        } else if player.rejectedInput {
            Label(L10n.text("Input was not applied. Check the value and try again."),
                  systemImage: "exclamationmark.triangle")
                .desktopUIFont(.callout)
        }
    }

    private var actions: some View {
        let revision = player.revision
        return SettingsPairLayout {
            HStack(spacing: 8) { playback }
            SettingsActions { manage(revision) }
        }
        .controlSize(.small)
    }

    @ViewBuilder private var playback: some View {
        if player.active {
            if player.phase == .running {
                Button(L10n.text("Pause"), systemImage: "pause", action: player.pause)
                    .accessibilityIdentifier("canvas-pause")
            } else {
                Button(L10n.text("Resume"), systemImage: "play", action: player.resume)
                    .accessibilityIdentifier("canvas-resume")
            }
            Button(L10n.text("Restart canvas"), systemImage: "arrow.counterclockwise") {
                if weekly { draft?.clearPlan(context: context) }
                player.start()
            }
                .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle()).help(L10n.text("Restart canvas"))
                .accessibilityIdentifier("canvas-reset")
        } else if player.phase == .starting {
            ProgressView(L10n.text("Starting canvas…")).controlSize(.small)
        } else {
            Button(player.phase == .failed ? L10n.text("Retry") : L10n.text("Interact"),
                   systemImage: "play") {
                if weekly { player.startWeekly(restoring: priorPlan) }
                else { player.start() }
            }
                .buttonStyle(.desktopFlatProminent)
                .fixedSize()
                .accessibilityIdentifier("canvas-start")
            Text(L10n.text("Preview")).desktopUIFont(.caption).foregroundStyle(.secondary)
        }
        if player.active || player.phase == .starting {
            Button(L10n.text("Stop"), systemImage: "stop") {
                if weekly { draft?.clearPlan(context: context) }
                player.stop()
            }
                .labelStyle(.iconOnly).buttonStyle(DesktopIconButtonStyle()).help(L10n.text("Stop"))
                .accessibilityIdentifier("canvas-stop")
        }
    }

    private func manage(_ revision: UUID) -> some View {
        Group {
            if !weekly { ChatCanvasVersions(context: context, document: document, state: player.frame.state) }
            ChatCanvasTransfer(context: context, document: document, frame: player.frame,
                               imageReady: player.frame.scene == nil || (player.active && content.scene.ready),
                               savedFile: $savedFile) {
                try await capture(revision: revision)
            }
        }
        .disabled(!player.settled || !context.isCurrent || (weekly && !player.active && priorPlan != nil))
    }

    @ViewBuilder private var artwork: some View {
        let idle = player.phase != .running
        let pause = idle || reduceMotion
        let generation = player.generation
        let send: (String, ComponentJSON) -> Void = { id, value in
            guard generation == player.generation, expanded == context.isExpanded else { return }
            player.send(id: id, value: value)
        }
        CanvasLayoutView(work: work, state: player.displayState, send: send)
            .disabled(idle)
            .clipped()
        if let drawing = player.frame.drawing {
            CanvasDrawingView(drawing: drawing, paused: pause || !drawingVisible,
                              controller: content.drawing) { id, value in
                guard value == .bool(true), work.controls.contains(where: { $0.kind == .button && $0.id == id }) else { return }
                send(id, value)
            }
                .disabled(idle)
                .onScrollVisibilityChange(threshold: 0.001) { drawingVisible = $0 }
                .clipped()
        }
        if let scene = player.frame.scene {
            if player.active {
                CanvasSceneView(scene: scene, paused: pause || !sceneVisible, controller: content.scene)
                    .frame(height: context.isExpanded ? 460 : 300)
                    .onScrollVisibilityChange(threshold: 0.001) { sceneVisible = $0 }
                    .clipped()
            } else if player.phase == .preview {
                Label(L10n.text("Choose Interact to load the 3D scene."), systemImage: "cube")
                    .desktopUIFont(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func capture(revision: UUID) async throws -> Data {
        func check() throws {
            try Task.checkCancellation()
            guard context.isCurrent, player.revision == revision, player.settled,
                  expanded == context.isExpanded else { throw CancellationError() }
        }
        try check()
        let data: Data
        if player.frame.scene != nil {
            guard player.active else { throw CocoaError(.fileReadUnknown) }
            data = try await content.scene.png()
        } else if player.frame.drawing != nil {
            data = try await content.drawing.png()
        } else {
            let layout = VStack(alignment: .leading, spacing: 14) {
                if weekly, let plan = WeeklyCanvasPlan(state: player.frame.state) {
                    ChatWeeklyCanvasTitle(plan: plan)
                    ChatWeeklyCanvas(plan: plan, active: false, send: nil)
                } else {
                    Text(verbatim: work.title).desktopUIFont(.title3, weight: .semibold)
                    CanvasLayoutView(work: work, state: player.frame.state, send: { _, _ in })
                }
            }
            .padding(24).frame(width: 960, alignment: .leading)
            .foregroundStyle(palette.text.color)
            .background(palette.surface.color)
            .environment(\.desktopAccent, accent)
            .environment(\.locale, L10n.locale)
            .environment(\.canvasLayoutSnapshot, true)
            .environment(\.desktopTypography, typography)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: layout)
            renderer.scale = 2
            var bytes: Data?
            renderer.render { size, draw in
                // Enforce a pixel cap before allocating a bitmap for tall grids.
                guard size.height > 0, size.height <= 3072, size.width == 960,
                      let bitmap = CGContext(data: nil, width: 1920, height: Int(ceil(size.height * 2)),
                                             bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                bitmap.scaleBy(x: 2, y: 2)
                draw(bitmap)
                if let image = bitmap.makeImage() {
                    bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                }
            }
            guard let bytes else { throw CocoaError(.fileReadUnknown) }
            data = bytes
        }
        try check()
        return data
    }
}

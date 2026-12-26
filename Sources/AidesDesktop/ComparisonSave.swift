import AidesCore
import AppKit
import SwiftUI

struct ComparisonSave: View {
    let context: ComponentComparison
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var panel: NSSavePanel?
    @ViewState private var saving: Task<Void, Never>?
    @ViewState private var saved = false
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: choose) {
                Label(saved ? L10n.text("CSV saved") : L10n.text("Export comparison to CSV…"),
                      systemImage: saved ? "checkmark.circle" : "square.and.arrow.up")
            }
            .buttonStyle(.desktopFlat)
            .disabled(saved || !context.allowsSaving || panel != nil || saving != nil)
            .accessibilityIdentifier("component-comparison-export")
            if failed {
                Text(L10n.text("CSV unavailable. Check storage access, run the comparison again and choose a new file name."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
        }
        .background { WorkspaceWindowAnchor(owner: owner) }
        .onDisappear {
            saving?.cancel()
            panel?.cancel(nil)
            panel = nil
        }
    }

    private func choose() {
        guard let window = owner.window, window.attachedSheet == nil, context.allowsSaving,
              !saved, panel == nil, saving == nil else { return }
        failed = false
        let choice = ReadingExport(basename: context.report.source.rawValue, suffix: "csv",
                                   scope: L10n.text("All original rows, including hidden series, and source details."))
        let picker = choice.panel()
        panel = picker
        saving = Task {
            defer { saving = nil; panel = nil }
            let response = await picker.beginSheetModal(for: window)
            guard !Task.isCancelled, owner.window === window, panel === picker, response == .OK,
                  let url = picker.url, choice.accepts(url) else { return }
            do {
                try await context.save(to: url)
                saved = true
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

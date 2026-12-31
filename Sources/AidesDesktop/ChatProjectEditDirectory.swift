import AidesCore
import SwiftUI

extension ProjectEditResults {
    func editSubject(_ items: [UUID], focused: ProjectEditFile?) -> String {
        let selected = Set(items)
        let targets = files.filter { selected.contains($0.id) }
        if let first = targets.first, targets.count == 1, let paths = first.directoryPaths {
            return L10n.text("folder creation") + " " + paths.joined(separator: L10n.text(", ", id: "summary.separator"))
        }
        if let focused { return focused.name }
        if targets.contains(where: { $0.directoryPaths != nil }) {
            return L10n.text("\(items.count) changes")
        }
        return L10n.plural("chatProjectEditDirectory.files", count: items.count)
    }

    /// A folder review addresses one indivisible chain of missing levels.
    /// Don't offer a decision if the paths shown could describe a different
    /// target or include extra ancestors. Older file rows omit this field.
    func validateDirectoryEdits() throws {
        guard files.contains(where: { $0.directoryPaths != nil }) else { return }
        let batches = Dictionary(grouping: files, by: \.operation)
        for file in files {
            guard let paths = file.directoryPaths else { continue }
            let parts = try ProjectRelativePath(file.name).components
            let removal = file.status != .verified && file.action == .undo
            guard batches[file.operation]?.count == 1, file.kind == (removal ? .delete : .create),
                  file.destination == nil, file.added == nil, file.removed == nil,
                  (1...parts.count).contains(paths.count) else { throw ServerError.invalidResponse }
            for (index, path) in paths.enumerated() {
                let depth = parts.count - paths.count + index + 1
                guard path.utf8.elementsEqual(parts.prefix(depth).joined(separator: "/").utf8)
                else { throw ServerError.invalidResponse }
            }
        }
    }
}

struct ChatProjectEditDirectory: View {
    let paths: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(paths, id: \.self) { path in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "folder").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                    Text(verbatim: path).textSelection(.enabled)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(L10n.text("Undo removes only the original folders created in this step, and only while they’re empty. Existing folders and later additions are kept."))
                .foregroundStyle(DesktopSecondary()).desktopUIFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("edit-folder-levels")
        .privacySensitive()
    }
}

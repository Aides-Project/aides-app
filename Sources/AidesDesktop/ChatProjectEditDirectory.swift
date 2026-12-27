import AidesCore
import SwiftUI

extension ProjectEditResults {
    func editSubject(_ items: [UUID], focused: ProjectEditFile?) -> String {
        let selected = Set(items)
        let targets = files.filter { selected.contains($0.id) }
        if let first = targets.first, targets.count == 1, let paths = first.directoryPaths {
            return ccText("folder creation", "创建文件夹") + " " + paths.joined(separator: ccText(", ", "，"))
        }
        if let focused { return focused.name }
        if targets.contains(where: { $0.directoryPaths != nil }) {
            return ccText("\(items.count) changes", "\(items.count) 项修改")
        }
        return ccText(items.count == 1 ? "1 file" : "\(items.count) files", "\(items.count) 个文件")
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
            Text(ccText("Undo removes only the original folders created in this step, and only while they’re empty. Existing folders and later additions are kept.",
                        "撤销只会移除本次创建、未被替换且仍为空的文件夹。原有文件夹和后来添加的内容都会保留。"))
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

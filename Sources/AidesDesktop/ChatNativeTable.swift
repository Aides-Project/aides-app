import AidesCore
import AppKit
import SwiftUI

/// AppKit keeps a single scroll origin for the sortable column headers and
/// virtualized rows. Native selection indexes never escape this adapter.
struct ChatNativeTable: NSViewRepresentable {
    let table: ChatTable
    let rows: [ChatTable.Row]
    @Binding var selected: Set<Int>
    @Binding var sort: [ChatTable.Sort]
    let missing: String
    let copyRows: () -> Void
    let menu: (Set<Int>) -> NSMenu
    let open: (Int) -> Void
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let view = Sheet()
        view.style = .plain
        view.backgroundColor = .clear
        view.usesAlternatingRowBackgroundColors = false
        view.intercellSpacing = .zero
        view.gridStyleMask = [.solidHorizontalGridLineMask]
        view.allowsColumnReordering = false
        view.allowsColumnResizing = false
        view.allowsMultipleSelection = true
        view.usesAutomaticRowHeights = true
        view.columnAutoresizingStyle = .noColumnAutoresizing
        view.headerView = Header()
        view.delegate = context.coordinator
        view.dataSource = context.coordinator
        view.target = context.coordinator
        view.doubleAction = #selector(Coordinator.openRow)
        view.coordinator = context.coordinator
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? Sheet else { return }
        context.coordinator.update(self, in: view)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: ChatNativeTable
        var layout: ChatTableLayout
        private var applying = false

        init(_ parent: ChatNativeTable) {
            self.parent = parent
            layout = ChatTableLayout(parent.table, metrics: ChatReadingMetrics(parent.typography))
        }

        func update(_ value: ChatNativeTable, in view: Sheet) {
            applying = true
            defer { applying = false }
            let rebuild = view.tableColumns.isEmpty || parent.table != value.table || parent.typography != value.typography
            let reload = rebuild || parent.rows != value.rows || parent.palette != value.palette || parent.missing != value.missing
            parent = value
            if rebuild {
                layout = ChatTableLayout(value.table, metrics: ChatReadingMetrics(value.typography))
                for column in view.tableColumns { view.removeTableColumn(column) }
                for (index, name) in value.table.columns.enumerated() {
                    let column = NSTableColumn(identifier: .init(String(index)))
                    column.title = name
                    column.headerToolTip = name
                    column.minWidth = layout.columns[index].minimum
                    column.sortDescriptorPrototype = NSSortDescriptor(key: String(index), ascending: true)
                    view.addTableColumn(column)
                }
                view.rowHeight = ceil(layout.bodySize * 2.8)
                view.resizeColumns(force: true)
            }
            let sort = value.sort.map { NSSortDescriptor(key: String($0.column), ascending: $0.order == .forward) }
            if view.sortDescriptors != sort { view.sortDescriptors = sort }
            if reload { view.reloadData() }
            view.gridColor = NSColor(value.palette.edge.color)
            view.headerView?.needsDisplay = true
            let indexes = IndexSet(value.rows.indices.filter { value.selected.contains(value.rows[$0].id) })
            if view.selectedRowIndexes != indexes {
                view.selectRowIndexes(indexes, byExtendingSelection: false)
                if indexes.count == 1, let first = indexes.first { view.scrollRowToVisible(first) }
            }
        }

        func remeasure(_ view: Sheet) {
            guard !applying else { return }
            applying = true
            let selected = view.selectedRowIndexes
            view.reloadData()
            view.selectRowIndexes(selected, byExtendingSelection: false)
            applying = false
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rows.count }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applying else { return }
            parent.sort = tableView.sortDescriptors.compactMap { descriptor in
                guard let key = descriptor.key, let index = Int(key), parent.table.columns.indices.contains(index) else { return nil }
                return .init(column: index, order: descriptor.ascending ? .forward : .reverse)
            }
            tableView.headerView?.needsDisplay = true
        }

        func ids(_ indexes: IndexSet) -> Set<Int> {
            Set(indexes.compactMap { parent.rows.indices.contains($0) ? parent.rows[$0].id : nil })
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let view = notification.object as? NSTableView else { return }
            parent.selected = ids(view.selectedRowIndexes)
        }

        @objc func openRow(_ view: NSTableView) {
            guard parent.rows.indices.contains(view.clickedRow) else { return }
            parent.open(parent.rows[view.clickedRow].id)
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            Row(palette: parent.palette)
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let index = Int(column.identifier.rawValue), parent.rows.indices.contains(row),
                  layout.columns.indices.contains(index) else { return nil }
            let value = parent.rows[row].cells[index]
            let text = ChatTable.text(value)
            let string = value == .null ? parent.missing : text.isEmpty ? "“”" : text
            let b = layout.bodySize
            let col = layout.columns[index]
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = col.alignment
            paragraph.minimumLineHeight = b * 1.5
            let font = col.numeric ? NSFont.monospacedDigitSystemFont(ofSize: b, weight: .regular) : NSFont.systemFont(ofSize: b)
            let color = value == .null ? parent.palette.secondary : parent.palette.text
            let label = NSTextField(wrappingLabelWithString: "")
            label.attributedStringValue = NSAttributedString(string: string, attributes: [
                .paragraphStyle: paragraph, .foregroundColor: NSColor(color.color),
                .font: value == .null ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
            ])
            label.setAccessibilityLabel(column.title)
            label.toolTip = string
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.required, for: .vertical)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let cell = NSTableCellView()
            cell.addSubview(label)
            cell.textField = label
            let insets = ChatTableLayout.insets(index, count: layout.columns.count, size: b)
            label.preferredMaxLayoutWidth = max(1, column.width - insets.leading - insets.trailing)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: insets.leading),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -insets.trailing),
                label.topAnchor.constraint(equalTo: cell.topAnchor, constant: b * 0.65),
                label.bottomAnchor.constraint(lessThanOrEqualTo: cell.bottomAnchor, constant: -b * 0.65)
            ])
            return cell
        }
    }

    final class Sheet: NSTableView {
        weak var coordinator: Coordinator?
        private var measured: CGFloat = 0

        override func layout() {
            super.layout()
            resizeColumns()
        }

        func resizeColumns(force: Bool = false) {
            guard let coordinator, let scroll = enclosingScrollView, scroll.contentSize.width > 0,
                  coordinator.layout.columns.count == tableColumns.count else { return }
            let width = floor(scroll.contentSize.width)
            guard force || width != measured else { return }
            measured = width
            let widths = coordinator.layout.widths(available: width)
            let changed = tableColumns.map(\.width) != widths
            if changed {
                for (column, width) in zip(tableColumns, widths) { column.width = width }
            }
            if let header = headerView as? Header { header.resize(coordinator) }
            if changed { coordinator.remeasure(self) }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self, event.charactersIgnoringModifiers == "c",
               event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
               !selectedRowIndexes.isEmpty, let coordinator {
                coordinator.parent.copyRows()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let index = row(at: convert(event.locationInWindow, from: nil))
            guard index >= 0, let coordinator else { return nil }
            let indexes = selectedRowIndexes.contains(index) ? selectedRowIndexes : IndexSet(integer: index)
            return coordinator.parent.menu(coordinator.ids(indexes))
        }
    }

    private final class Row: NSTableRowView {
        let palette: DesktopPalette
        var hovering = false { didSet { needsDisplay = true } }

        init(palette: DesktopPalette) {
            self.palette = palette
            super.init(frame: .zero)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        required init?(coder: NSCoder) { nil }

        override func mouseEntered(with event: NSEvent) { hovering = true }
        override func mouseExited(with event: NSEvent) { hovering = false }
        override func drawBackground(in dirtyRect: NSRect) {
            if hovering {
                NSColor(palette.hover.background).setFill()
                bounds.fill()
            }
        }
        override func drawSelection(in dirtyRect: NSRect) {
            NSColor(palette.selection.background).setFill()
            bounds.fill()
        }
        override func drawSeparator(in dirtyRect: NSRect) {
            NSColor(palette.edge.color).setFill()
            NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        }
    }

    private final class Header: NSTableHeaderView {
        private func title(_ column: NSTableColumn, index: Int, _ coordinator: Coordinator) -> NSAttributedString {
            let size = coordinator.layout.headerSize
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = coordinator.layout.columns[index].alignment
            paragraph.minimumLineHeight = size * 1.5
            paragraph.lineBreakMode = .byWordWrapping
            return NSAttributedString(string: column.title, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium), .paragraphStyle: paragraph,
                .foregroundColor: NSColor(coordinator.parent.palette.secondary.color)
            ])
        }

        func resize(_ coordinator: Coordinator) {
            guard let tableView else { return }
            let h = coordinator.layout.headerSize
            var height = h * 1.5
            for (index, column) in tableView.tableColumns.enumerated() {
                let inset = ChatTableLayout.insets(index, count: tableView.tableColumns.count, size: h)
                let width = max(1, column.width - inset.leading - inset.trailing - h)
                let title = title(column, index: index, coordinator)
                height = max(height, title.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                        options: .usesLineFragmentOrigin).height)
            }
            let target = ceil(min(height, h * 3) + h * 1.3)
            if frame.height != target {
                let scroll = tableView.enclosingScrollView
                let offset = scroll?.contentView.bounds.minY ?? 0
                let delta = target - frame.height
                setFrameSize(NSSize(width: frame.width, height: target))
                scroll?.tile()
                if let scroll {
                    scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: offset - delta))
                }
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let table = tableView as? Sheet, let coordinator = table.coordinator,
                  coordinator.layout.columns.count == table.tableColumns.count else { return }
            let palette = coordinator.parent.palette
            let h = coordinator.layout.headerSize
            NSColor(palette.surface.color).setFill()
            bounds.fill()
            for (index, column) in table.tableColumns.enumerated() {
                let rect = headerRect(ofColumn: index)
                let inset = ChatTableLayout.insets(index, count: table.tableColumns.count, size: h)
                let right = coordinator.layout.columns[index].alignment == .right
                let content = NSRect(x: rect.minX + inset.leading + (right ? h : 0), y: h * 0.65,
                                     width: max(1, rect.width - inset.leading - inset.trailing - h), height: rect.height - h * 1.3)
                title(column, index: index, coordinator).draw(with: content, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                let sort = table.sortDescriptors.first
                let active = sort?.key == column.identifier.rawValue
                let arrow = active ? (sort?.ascending == true ? "↑" : "↓") : "↕"
                let point = NSPoint(x: right ? content.minX - h : content.maxX, y: content.minY + h * 0.15)
                (arrow as NSString).draw(at: point, withAttributes: [.font: NSFont.systemFont(ofSize: h),
                                                                     .foregroundColor: NSColor(palette.secondary.color)])
            }
            NSColor(palette.edge.mix(palette.secondary, 0.26).color).setFill()
            NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        }
    }
}

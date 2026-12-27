import AidesCore
import CoreGraphics

/// Instance identities only, never an image, snapshot of private readings or
/// a cached authorization. Live cards continue observing the original grants.
/// The set can only shrink until the current gesture ends.
struct WidgetDragResidents {
    private var ids = Set<String>()
    var count: Int { ids.count }
    func contains(_ id: String) -> Bool { ids.contains(id) }

    init() {}

    init(grid: WidgetGrid, geometry: WidgetGridGeometry, viewport: CGRect) {
        for item in grid.items where Self.visible(item, geometry: geometry, viewport: viewport) {
            ids.insert(item.id)
        }
    }

    func retainingVisible(in grid: WidgetGrid, geometry: WidgetGridGeometry, viewport: CGRect) -> Self {
        var remaining = self
        for id in ids {
            guard let item = grid[id], Self.visible(item, geometry: geometry, viewport: viewport) else {
                remaining.ids.remove(id)
                continue
            }
        }
        return remaining
    }

    private static func visible(_ item: WidgetGridItem, geometry: WidgetGridGeometry, viewport: CGRect) -> Bool {
        guard let frame = geometry.frame(for: item) else { return false }
        let clip = frame.intersection(viewport)
        // Existing panels start observing at 0.1–1% visibility. Drop the
        // live branch slightly earlier to avoid edge jitter restarting a read.
        return !clip.isEmpty && clip.width * clip.height > frame.width * frame.height * 0.02
    }
}

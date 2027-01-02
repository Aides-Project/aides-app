import SwiftUI

/// Chat destinations, drafts and settings embed these same panels in an
/// existing scroll view. Only an Area page owns the workspace chrome.
enum ComponentPagePlacement {
    case embedded, workspace, account
}

extension EnvironmentValues {
    @Entry var componentPagePlacement = ComponentPagePlacement.embedded
}

struct ComponentPageSurface<Actions: View, Content: View>: View {
    @Environment(\.componentPagePlacement) private var placement
    let title: String
    var spacing: CGFloat = 12
    var showsInlineTitle = true
    var topAnchor: String? = nil
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let content: () -> Content

    var body: some View {
        switch placement {
        case .workspace:
            WorkspacePageLayout(title, id: "component-header") {
                actions()
            } content: {
                ComponentPageScroll {
                    if let topAnchor {
                        VStack(alignment: .leading, spacing: spacing, content: content).id(topAnchor)
                    } else {
                        VStack(alignment: .leading, spacing: spacing, content: content)
                    }
                }
            }
            .environment(\.componentPagePlacement, .embedded)
        case .embedded, .account:
            VStack(alignment: .leading, spacing: spacing) {
                if showsInlineTitle {
                    HStack(spacing: 8) {
                        if placement == .embedded {
                            Text(verbatim: title).desktopUIFont(.title2, weight: .semibold)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        actions()
                    }.id(topAnchor ?? "component-inline-header")
                }
                content()
            }
            .environment(\.componentPagePlacement, .embedded)
        }
    }
}

struct ComponentPageScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, WorkspacePageMetrics.horizontalInset)
                .padding(.top, 14)
                .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Supplied by the live area route only. Embedded readers do not get a
/// workspace management action or access to its current navigation lease.
struct ComponentPageSourceActions {
    let open: (String) -> Void
    let manage: WorkspaceManageFeaturesButton?
}

/// Keep a single instance of each button, picker and presentation anchor
/// across width changes. An installation with no actions reserves no space.
struct ComponentPageFooter<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group(subviews: content()) { items in
            if !items.isEmpty {
                WorkspacePageFooter {
                    ComponentFooterLayout {
                        ForEach(items) { $0 }
                    }
                    .buttonStyle(.desktopFlat)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("component-footer")
                }
            }
        }
    }
}

private struct ComponentFooterLayout: Layout {
    let gap: CGFloat = 8

    private func measure(_ views: Subviews, width: CGFloat?) -> [CGRect] {
        let limit = width ?? .infinity
        var rects = [CGRect]()
        var x: CGFloat = 0
        var y: CGFloat = 0
        var height: CGFloat = 0
        var row = 0
        func centerRow() {
            for index in row..<rects.count {
                rects[index].origin.y = y + (height - rects[index].height) / 2
            }
        }
        for view in views {
            var size = view.sizeThatFits(.unspecified)
            if size.width > limit {
                size = view.sizeThatFits(.init(width: limit, height: nil))
            }
            if x > 0 && x + size.width > limit {
                centerRow()
                row = rects.count
                x = 0
                y += height + gap
                height = 0
            }
            rects.append(CGRect(origin: .init(x: x, y: y), size: size))
            height = max(height, size.height)
            x += size.width + gap
        }
        centerRow()
        return rects
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rects = measure(subviews, width: proposal.width)
        return CGSize(width: rects.map(\.maxX).max() ?? 0, height: rects.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, rect) in zip(subviews, measure(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                       proposal: ProposedViewSize(rect.size))
        }
    }
}

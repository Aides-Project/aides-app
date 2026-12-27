import AidesCore
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AreaComponentCardTests {
    private func installation(_ id: String, _ name: String, source: String = "local") -> ComponentJSON {
        .object(["id": .string(id), "generation": .string(UUID().uuidString), "source": .string(source),
                 "manifest": .object(["name": .string(name)])])
    }

    @Test func capabilitiesFollowThisGenerationEvenWithoutGrants() {
        let definition: ComponentJSON = .object(["id": .string("agenda")])
        let calendar = installation("calendar", "Calendar")
            .updating("bindings", .array([]))
            .updating("manifest", .object([
                "widgets": .array([definition]), "skills": .array([definition]),
                "views": .array([definition, definition]), "connectors": .array([definition, definition])
            ]))
        #expect(AreaCardCapability.list(in: calendar) == [.connector, .skill, .view, .widget])
        let next = calendar.updating("generation", .string(UUID().uuidString))
            .updating("manifest", .object(["views": .array([definition])]))
        #expect(AreaCardCapability.list(in: next) == [.view])
        #expect(AreaCardCapability.view.title == ccText("View", "视图"))
        let missing = next.updating("manifest", nil).updating("bindings", .array([definition]))
        #expect(AreaCardCapability.list(in: missing).isEmpty)
    }

    @Test func duplicateNamesRetainSourceAndDistinguishIdenticalPrefixes() {
        let first = installation("12345678-a", "GitHub")
        let second = installation("12345678-b", "GitHub")
        let third = installation("12345678-c", "GitHub", source: "github")
            .updating("repository", .string("Aides-Project/comp-github"))
        let unique = installation("12345678-d", "YouTube")
        let labels = AreaCardGridMetrics.sources(for: [first, second, unique, third])
        #expect(labels[unique.fieldID] == nil)
        #expect(labels[first.fieldID] != labels[second.fieldID])
        #expect(labels[first.fieldID]?.contains(first.fieldID) == true)
        #expect(labels[third.fieldID]?.contains("Aides-Project/comp-github") == true)
    }

    @Test func adaptiveMinimumsFollowInterfaceSize() {
        func columns(_ width: CGFloat, _ font: CGFloat) -> Int {
            let gap = AreaCardGridMetrics.spacing
            return max(1, Int((width + gap) / (AreaCardGridMetrics.minimumWidth(font: font) + gap)))
        }
        #expect(columns(680, 13) == 2)
        #expect(columns(680, 15) == 2)
        #expect(columns(420, 13) == 1)
        #expect(columns(886, 20) == 1)
        #expect(columns(1040, 13) == 3)
    }

    @Test func tagsWrapAtWholeLabelBoundaries() {
        let sizes = [CGSize(width: 64, height: 19), CGSize(width: 32, height: 20),
                     CGSize(width: 36, height: 18), CGSize(width: 46, height: 19)]
        let frames = AreaCardTags.frames(sizes, width: 100)
        #expect(frames.map(\.size) == sizes)
        #expect(frames.map(\.origin) == [.zero, CGPoint(x: 68, y: 0), CGPoint(x: 0, y: 24), CGPoint(x: 40, y: 24)])
        #expect(AreaCardTags.frames(sizes, width: 240).allSatisfy { $0.minY == 0 })
        #expect(AreaCardTags.frames([], width: 0).isEmpty)
    }
}

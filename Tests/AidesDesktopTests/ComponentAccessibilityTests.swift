import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentAccessibilityTests {
    @Test func compositeDescriptionsBelongToGroupsAndButtonLabelsStayIndividual() {
        let grouped = ComponentRenderer.groupedAccessibilityTypes
        #expect(grouped.isSuperset(of: ["calendar", "plot", "dateRange", "table", "form", "multiselect"]))
        #expect(grouped.isDisjoint(with: ["button", "toggle", "icon", "slider"]))
    }

    @Test func eachNewEventButtonHasADistinctLocalizedDateAcrossNewYear() throws {
        let start = try #require(CivilDate.parse("2026-12-29"))
        for (language, add) in [("en", "New event"), ("zh-Hans", "新建日程"), ("fr-CA", "Ajouter")] {
            let labels = try (0..<7).map { offset in
                let day = try #require(CivilDate.calendar.date(byAdding: .day, value: offset, to: start))
                return PresentationCalendar.newEventLabel(add, day: day, locale: Locale(identifier: language))
            }
            #expect(Set(labels).count == 7)
            #expect(labels.allSatisfy { $0.hasPrefix(add + "\n") })
            #expect(labels.first?.contains("2026") == true)
            #expect(labels.last?.contains("2027") == true)
        }
    }

    @Test func replacementNoticeNamesTheNextStepWithoutShowingDraftOrRecordFields() throws {
        let page = try ComponentPage(.object([
            "title": .string("Notes"),
            "layout": .array([.object(["type": .string("text"), "text": .string("Example")])])
        ]))
        let draft = ComponentJSON.object(["body": .string("private draft")])
        let create = ComponentRenderer.Replacement(action: nil, row: .null, fields: draft,
                                                  binding: nil, page: page.content)
        let open = ComponentRenderer.Replacement(action: "edit", row: .string("private row"), fields: draft,
                                                binding: nil, page: page.content)
        #expect(create.notice(on: page) != open.notice(on: page))
        for target in [create, open] {
            #expect(target.notice(on: page).contains(page.title))
            #expect(!target.notice(on: page).contains("private"))
            #expect(!target.current(fields: .null, binding: nil, page: page.content))
        }
    }
}

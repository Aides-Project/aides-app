import AidesCore
import Foundation

/// Do not let the client choose an arbitrary floating-point position. Resolve
/// the gap again at commit, including adjacent revisions even if IDs match.
struct TrelloPlacement {
    let fields: [String:CJ]
    let position: CJ

    init(_ scope: TrelloScope, _ board: TrelloBoard, _ card: TrelloCard) throws {
        let target = scope.text("section"), after = scope.text("after")
        guard !board.partial, let list = board.lists[target] else { throw ComponentAdapterError.conflict }
        let column = board.cards.filter { $0.section == target && $0.id != card.id }
        guard zip(column,column.dropFirst()).allSatisfy({ $0.pos < $1.pos }) else {
            throw ComponentAdapterError.conflict
        }
        let index: Int
        if after == "top" { index = 0 }
        else if let offset = column.firstIndex(where: { $0.id == after }) { index = offset + 1 }
        else { throw ComponentAdapterError.conflict }
        let left = index == 0 ? nil : column[index - 1]
        let right = index == column.count ? nil : column[index]
        if let left, let right {
            let pos = left.pos + (right.pos - left.pos) / 2
            guard pos > left.pos, pos < right.pos, pos.isFinite else { throw ComponentAdapterError.conflict }
            position = .number(pos)
        } else {
            position = .string(left == nil ? "top" : "bottom")
        }
        let stamp = try scope.version(.array([.string(board.version),card.raw,.string(target),
                                              left?.raw ?? .null,right?.raw ?? .null]))
        fields = ["previous":.string(card.name),"section":.string(target),"sectionName":.string(list),
                  "after":.string(after),"afterName":.string(left?.name ?? "top"),
                  "before":.string(right?.id ?? "bottom"),"beforeName":.string(right?.name ?? "bottom"),
                  "positionVersion":.string(stamp)]
    }

    func verify(_ board: TrelloBoard, _ card: TrelloCard) throws {
        let sorted = board.cards.filter { $0.section == card.section }
        guard !board.partial, fields["section"] == .string(card.section),
              let index = sorted.firstIndex(where: { $0.id == card.id }),
              zip(sorted,sorted.dropFirst()).allSatisfy({ $0.pos < $1.pos }),
              fields["after"] == .string(index > 0 ? sorted[index - 1].id : "top"),
              fields["before"] == .string(index + 1 < sorted.count ? sorted[index + 1].id : "bottom")
        else { throw ComponentAdapterError.unknown }
    }
}

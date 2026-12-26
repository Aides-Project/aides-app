import AidesCore
import Foundation

/// The only durable action arguments. Never copy a user's instruction, file
/// name, query, search result, or model-generated parameters into the journal.
enum AreaHandoffAction: Codable, Equatable, Sendable {
    case shiftEvent(minutes: Int)
    case addTravelEvent(reference: String)

    case markRead
    case rename(nameDigest: String)
    case pauseRule

    var calendar: Bool {
        switch self {
        case .shiftEvent, .addTravelEvent: true
        default: false
        }
    }

    var kind: WorkspaceSourceKind {
        switch self {
        case .shiftEvent, .addTravelEvent: .record
        case .markRead: .external
        case .rename: .file
        case .pauseRule: .rule
        }
    }
}

/// Ephemeral, bounded command grammar. Only the authenticated current user
/// message enters it. A lookup result may identify an object but cannot supply
/// an action, a missing argument, a destination, or another instruction.
struct AreaHandoffIntent: Equatable, Sendable {
    let action: AreaHandoffAction
    let query: String
    let area: UUID?
    var weekday: Int?
    var time: String?
    var newName: String?

    enum Issue: Error, Equatable {
        case ambiguous, unavailable, target, incomplete

        func message(chinese: Bool) -> String {
            switch (self, chinese) {
            case (.ambiguous, true): "有多个匹配项。请指定来源或具体时间，再说明要做的修改。"
            case (.unavailable, true): "无法核对唯一的来源和版本。请重新选择原始条目并说明修改内容。"
            case (.target, true): "目标对话不可用或与来源不符。请重新选择归属领域的对话。"
            case (.incomplete, true): "请明确要修改的条目和具体改动。目前尚未发送请求。"
            case (.ambiguous, false): "Several items match. Specify the source or time and the change you want."
            case (.unavailable, false): "I could not verify a unique source and version. Select the original item and specify the change again."
            case (.target, false): "The destination is unavailable or does not match the source. Choose a conversation in the owning area."
            case (.incomplete, false): "Specify the item and the exact change. No request has been sent."
            }
        }
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.range.length == text.utf16.count else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }

    private static func duration(_ raw: String) -> Int? {
        switch raw.lowercased() {
        case "半小时", "半个小时", "三十分钟", "half an hour": return 30
        case "一刻钟", "十五分钟": return 15
        case "一小时", "一个小时", "an hour", "one hour": return 60
        case "两小时", "两个小时", "two hours": return 120
        default:
            guard let parts = captures(#"^([1-9][0-9]{0,2})\s*(分钟|小时|minutes?|mins?|hours?)$"#, in: raw),
                  let number = Int(parts[0]) else { return nil }
            let minutes = number * (parts[1] == "小时" || parts[1].lowercased().hasPrefix("h") ? 60 : 1)
            return minutes <= 720 ? minutes : nil
        }
    }

    private static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") &&
            name.rangeOfCharacter(from: .controlCharacters.union(.init(charactersIn: "/\\:"))) == nil
    }

    private static func areaPrefix(_ text: inout String, areas: [Area]) throws -> UUID? {
        let candidates = areas.compactMap { item -> (UUID, Int)? in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let prefixes = [name, "「" + name + "」"].flatMap { base in
                ["领域的", "领域中", "日历里的", "日历里", "日历中", "日历的", "日历", "中的", "里的", "的",
                 " calendar ", " area ", " "].map { base + $0 }
            }
            guard let match = prefixes.filter({ text.lowercased().hasPrefix($0.lowercased()) })
                .max(by: { $0.count < $1.count }) else { return nil }
            return (item.id, match.count)
        }
        guard candidates.count <= 1 else { throw Issue.ambiguous }
        guard let candidate = candidates.first else { return nil }
        text.removeFirst(candidate.1)
        return candidate.0
    }

    static func parse(_ message: String, areas: [Area]) throws -> Self? {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 768,
              text.rangeOfCharacter(from: .controlCharacters.union(.init(charactersIn: "?!？；;，,：“”\u{22}`>"))) == nil,
              text.range(of: #"不要|别把|能否|能不能|可以|是否|想知道|看看|假如|如果|请问|举例|转述|原文|引用|下列|然后|并且|以及|\b(if|whether|or|and|not|could|should|would|can|example|quoted)\b"#,
                         options: [.regularExpression,.caseInsensitive]) == nil else { return nil }
        if text.hasSuffix("。") { text.removeLast() }
        if text.hasSuffix(".") {
            guard text.range(of: #"改名|重命名|rename"#, options: [.regularExpression,.caseInsensitive]) == nil else { throw Issue.incomplete }
            text.removeLast()
        }
        text = text.replacingOccurrences(of: #"^(?:请(?:帮我)?|帮我|please +)"#, with: "",
                                         options: [.regularExpression,.caseInsensitive])
        let travel = #"([a-f0-9]{20}) ([0-9]{4}-[0-9]{2}-[0-9]{2}) ([0-9]{2}:[0-9]{2}) ([A-Za-z0-9_+/-]{1,80})"#
        if let parts = captures("^Add travel event " + travel + " to (.+?) calendar$", in: text)
            ?? captures("^将行程 " + travel + " 添加到「(.+?)」日历$", in: text) {
            let owners = areas.filter { $0.name == parts[4] }
            guard owners.count == 1, let owner = owners.first else { throw Issue.ambiguous }
            return .init(action: .addTravelEvent(reference: parts[0]), query: parts.prefix(4).joined(separator: " "), area: owner.id)
        }
        var noun: String
        let action: AreaHandoffAction
        var newName: String?
        if let parts = captures(#"^(?:把|将)(.+?)(推迟|延后|后移|推后|提前)(.+)$"#, in: text) {
            guard let length = duration(parts[2]) else { throw Issue.incomplete }
            noun = parts[0]
            action = .shiftEvent(minutes: parts[1] == "提前" ? -length : length)
        } else if let parts = captures(#"^(postpone|delay|move) (?:the )?(.+?) (?:back |later )?(?:by )?([0-9]{1,3} *(?:minutes?|mins?|hours?)|half an hour|an hour|one hour|two hours)( later)?$"#, in: text) {
            guard let length = duration(parts[2]),
                  parts[0].lowercased() != "move" || !parts[3].isEmpty || text.lowercased().contains(" later by ") else {
                throw Issue.incomplete
            }
            noun = parts[1]
            action = .shiftEvent(minutes: length)
        } else if let parts = captures(#"^(?:把|将)(.+?)标(?:记)?为已读$"#, in: text)
                    ?? captures(#"^mark (?:the )?(.+) as read$"#, in: text) {
            noun = parts[0]
            action = .markRead
        } else if let parts = captures(#"^(?:把|将)(.+?)(?:重命名|改名)(?:为|成)(.+)$"#, in: text)
                    ?? captures(#"^rename (?:the )?(.+?) to (.+)$"#, in: text) {
            noun = parts[0]
            guard safeName(parts[1]) else { throw Issue.incomplete }
            newName = parts[1]
            action = .rename(nameDigest: try TaskBasis.fingerprint(parts[1]))
        } else if let parts = captures(#"^(?:暂停|pause (?:the )?)(.+)$"#, in: text) {
            noun = parts[0]
            action = .pauseRule
        } else { return nil }
        guard noun.utf8.count <= 256, !noun.contains("。"), !noun.contains("「把") else { throw Issue.incomplete }
        let area = try areaPrefix(&noun, areas: areas)
        var weekday: Int?
        var time: String?
        switch action {
        case .addTravelEvent: throw Issue.incomplete
        case .shiftEvent:
            if let day = captures(#"^(?:周|星期)([日天一二三四五六])的?(.+)$"#, in: noun) {
                weekday = ["日":1,"天":1,"一":2,"二":3,"三":4,"四":5,"五":6,"六":7][day[0]]
                noun = day[1]
            } else if let day = captures(#"^(Sunday|Monday|Tuesday|Wednesday|Thursday|Friday|Saturday)(?:'s)? (.+)$"#, in: noun) {
                weekday = ["sunday","monday","tuesday","wednesday","thursday","friday","saturday"].enumerated()
                    .first(where: { $0.element.lowercased() == day[0].lowercased() }).map { $0.offset + 1 }
                guard weekday != nil else { throw Issue.incomplete }
                noun = day[1]
            }
            if let clock = captures(#"^(上午|下午|晚上|早上|中午)?([0-9]{1,2}|[一二两三四五六七八九十]|十一|十二)(?:点(半)?|:([0-5][0-9]))的?(.+)$"#, in: noun) {
                let hours = ["一":1,"二":2,"两":2,"三":3,"四":4,"五":5,"六":6,"七":7,"八":8,"九":9,"十":10,"十一":11,"十二":12]
                guard var hour = Int(clock[1]) ?? hours[clock[1]], (0...23).contains(hour) else { throw Issue.incomplete }
                if !clock[0].isEmpty {
                    guard (1...12).contains(hour) else { throw Issue.incomplete }
                    if ["下午","晚上","中午"].contains(clock[0]) { hour = hour % 12 + 12 }
                    else if hour == 12 { throw Issue.incomplete }
                } else if (1...12).contains(hour) && clock[3].isEmpty { throw Issue.incomplete }
                time = String(format: "%02d", hour) + ":" + (clock[3].isEmpty ? (clock[2].isEmpty ? "00" : "30") : clock[3])
                noun = clock[4]
            }
        case .markRead:
            noun = noun.replacingOccurrences(of: #"^(?:邮件|email |mail )"#, with: "", options: [.regularExpression,.caseInsensitive])
        case .rename:
            noun = noun.replacingOccurrences(of: #"^(?:文件|file )"#, with: "", options: [.regularExpression,.caseInsensitive])
        case .pauseRule:
            noun = noun.replacingOccurrences(of: #"^(?:自动化规则|自动化|规则|automation |rule )"#, with: "", options: [.regularExpression,.caseInsensitive])
        }
        if noun.hasPrefix("「"), noun.hasSuffix("」") { noun = String(noun.dropFirst().dropLast()) }
        noun = noun.trimmingCharacters(in: .whitespaces)
        guard !noun.isEmpty, !noun.contains("「"), !noun.contains("」"), !noun.contains(":"),
              noun.range(of: #"推迟|提前|暂停|标为已读|改名|重命名|\b(mark|postpone|delay|pause|rename)\b"#,
                         options: [.regularExpression,.caseInsensitive]) == nil else { throw Issue.incomplete }
        return .init(action: action, query: noun, area: area, weekday: weekday, time: time, newName: newName)
    }
}

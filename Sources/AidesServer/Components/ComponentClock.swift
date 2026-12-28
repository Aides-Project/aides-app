import Foundation
import AidesCore

/// Constructed once by the host. Caller supplies a region, never an instant.
struct ComponentClock {
    #if DEBUG
    /// Scoped to one synthetic host tick. Explicit caller dates still win.
    @TaskLocal static var fixtureInstant: Date?
    #endif
    private static var currentInstant: Date {
        #if DEBUG
        if let fixtureInstant { return fixtureInstant }
        #endif
        return .now
    }

    static func context(at instant:Date = currentInstant, zone:String? = nil, locale:String? = nil) throws -> CJ {
        let region = zone ?? TimeZone.current.identifier
        let language = locale ?? Locale.current.identifier(.bcp47)
        guard let timeZone = TimeZone(identifier:region), language.utf8.count <= 80,
              language.wholeMatch(of:/[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*/) != nil else { throw ComponentAdapterError.invalid }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = timeZone
        let date = calendar.dateComponents([.year,.month,.day],from:instant)
        let day = String(format:"%04d-%02d-%02d", date.year ?? 0,date.month ?? 0,date.day ?? 0)
        return .object(["now":.string(instant.ISO8601Format()),"timeZone":.string(region),
                        "today":.string(day),"locale":.string(language),
                        "offsetMinutes":.int(timeZone.secondsFromGMT(for:instant)/60)])
    }
}

struct CivilTimeFields {
    let collection: String
    let date: String
    let time: String
    let zone: String

    init(_ value:CJ, dataset:CJ) throws {
        try value.fields("collection date time timeZone","civilTimes")
        collection = try value.field("collection")
        date = try value.field("date")
        time = try value.field("time")
        zone = try value.field("timeZone")
        guard Set([date,time,zone]).count == 3,
              let properties = dataset["collections"]?.list.first(where: { $0["id"]?.text == collection })?["schema"]?["properties"],
              properties[date]?["format"] == .string("date"), properties[time]?["type"] == .string("string"),
              properties[zone]?["type"] == .string("string") else { throw ComponentAdapterError.invalid }
    }

    func validate(_ record:CJ) throws {
        guard let day = record[date]?.stringValue, let clock = record[time]?.stringValue,
              let region = record[zone]?.stringValue else { throw ComponentAdapterError.invalid }
        if clock.isEmpty && region.isEmpty { return }
        guard clock.wholeMatch(of:/([01][0-9]|2[0-3]):[0-5][0-9]/) != nil,
              let zone = TimeZone(identifier:region),
              let anchor = try? Date(day+"T00:00:00Z",strategy:.iso8601) else { throw ComponentAdapterError.invalid }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        var target = DateComponents()
        target.year = Int(day.prefix(4))
        target.month = Int(day.dropFirst(5).prefix(2))
        target.day = Int(day.suffix(2))
        target.hour = Int(clock.prefix(2))
        target.minute = Int(clock.suffix(2))
        target.second = 0
        let start = anchor.addingTimeInterval(-86400)
        let first = calendar.nextDate(after:start,matching:target,matchingPolicy:.strict,repeatedTimePolicy:.first)
        let last = calendar.nextDate(after:start,matching:target,matchingPolicy:.strict,repeatedTimePolicy:.last)
        guard first != nil, first == last else { throw StorageError("This local time is missing or ambiguous. Choose another time.") }
    }

    static func rules(for dataset:CJ) throws -> [Self] {
        guard let raw = dataset["civilTimes"] else { return [] }
        guard let rules = raw.arrayValue, (1...16).contains(rules.count) else { throw ComponentAdapterError.invalid }
        return try rules.map { try Self($0,dataset:dataset) }
    }
}

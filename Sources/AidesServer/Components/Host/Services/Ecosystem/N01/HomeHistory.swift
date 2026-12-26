import AidesCore
import Foundation

/// A dedicated REST grant. No Assist bearer or ambient administrator token
/// can be used here. Read only a bound sensor, not the state list.
struct HomeHistory: Sendable {
    let sensor, instance: String
    let get: @Sendable ([String],[URLQueryItem]) async throws -> (Int,CJ)

    struct Sample: Equatable {
        let date: Date
        let value: Double?
    }

    /// /states/{id} returns an object, /history/period returns nested arrays.
    /// Wrap the original bytes so the object-only validator checks every key
    /// before decoding. Only the envelope may add a level or a member.
    static func decode(_ data: Data) throws -> CJ {
        guard data.count <= 1_048_576 else { throw ComponentAdapterError.limit }
        var wrapped = Data(#"{"response":"#.utf8)
        wrapped.append(data)
        wrapped.append(125)
        guard let document = try? ComponentJSONDocument.decode(wrapped,path:"history",maxDepth:17),
              document.objectValue?.count == 1, let value = document["response"]
        else { throw ComponentAdapterError.invalid }
        if value.arrayValue != nil {
            let records = try periodRecords(value)
            guard records.allSatisfy({ $0.objectValue != nil }) else { throw ComponentAdapterError.invalid }
        } else if value["entity_id"]?.stringValue == nil {
            throw ComponentAdapterError.invalid
        }
        return value
    }

    private static func periodRecords(_ body: CJ) throws -> [CJ] {
        guard let groups = body.arrayValue, groups.count <= 1 else { throw ComponentAdapterError.denied }
        if groups.isEmpty { return [] }
        guard let records = groups.first?.arrayValue else { throw ComponentAdapterError.invalid }
        guard records.count <= 2048 else { throw ComponentAdapterError.limit }
        return records
    }

    static func date(_ raw: CJ?) throws -> Date {
        guard let text = raw?.stringValue, text.utf8.count <= 40,
              text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              let date = try? Date(text,strategy:Date.ISO8601FormatStyle(includingFractionalSeconds:text.contains(".")))
        else { throw ComponentAdapterError.invalid }
        return date
    }

    func result(_ status: String, end: Date, unit: String = "", rows: [CJ] = []) -> CJ {
        .object(["source":.string(instance),"sensor":.string(sensor),"unit":.string(unit),
                 "status":.string(status),"asOf":.string(end.ISO8601Format()),"items":.array(rows)])
    }

    func current() async throws -> (kind:String,unit:String)? {
        let (status,body) = try await get(["api","states",sensor],[])
        if status == 404 { return nil }
        guard status == 200, body["entity_id"] == .string(sensor),
              let attributes = body["attributes"], let kind = attributes["device_class"]?.stringValue,
              let unit = attributes["unit_of_measurement"]?.stringValue,
              HomeRoom.checkedSensor("1",unit:unit,kind:kind) else { throw ComponentAdapterError.denied }
        return (kind,unit)
    }

    func samples(_ body: CJ, from: Date, to: Date, kind:String, unit:String) throws -> [Sample] {
        let records = try Self.periodRecords(body)
        var samples = [Sample]()
        for row in records {
            guard row["entity_id"] == .string(sensor), let state = row["state"]?.stringValue
            else { throw ComponentAdapterError.denied }
            let date = try Self.date(row["last_updated"] ?? row["last_changed"])
            guard date >= from, date <= to, samples.last.map({ date >= $0.date }) ?? true
            else { throw ComponentAdapterError.invalid }
            let sample: Sample
            if state == "unavailable" || state == "unknown" {
                sample = Sample(date:date,value:nil)
            } else {
                guard row["attributes"]?["device_class"] == .string(kind),
                      row["attributes"]?["unit_of_measurement"] == .string(unit),
                      HomeRoom.checkedSensor(state,unit:unit,kind:kind),
                      let number = Double(state), abs(number) <= 1e15 else { throw ComponentAdapterError.invalid }
                sample = Sample(date:date,value:number)
            }
            if let previous = samples.last, sample.date == previous.date {
                guard sample == previous else { throw ComponentAdapterError.conflict }
                continue
            }
            samples.append(sample)
        }
        return samples
    }

    func trend(hours: String, now:Date = Date()) async throws -> CJ {
        guard sensor.wholeMatch(of: /sensor\.[a-z0-9_]{1,80}/) != nil, ["1","6","24","72"].contains(hours),
              let hourCount = Int(hours) else { throw ComponentAdapterError.denied }
        let end = Date(timeIntervalSince1970:floor(now.timeIntervalSince1970))
        guard let info = try await current() else { return result("removed",end:end) }
        let span = Double(hourCount * 3600)
        let start = end.addingTimeInterval(-span)
        var cursor = start, width = min(span,21600.0)
        var bins = [Int:Sample](), requests = 0, count = 0
        while cursor < end {
            try Task.checkCancellation()
            requests += 1
            guard requests <= 24 else { throw ComponentAdapterError.limit }
            let next = min(cursor.addingTimeInterval(width),end)
            let query = [URLQueryItem(name:"filter_entity_id",value:sensor),.init(name:"end_time",value:next.ISO8601Format()),
                         .init(name:"significant_changes_only",value:"0")]
            do {
                let (status,body) = try await get(["api","history","period",cursor.ISO8601Format()],query)
                if status == 404 { return result("disabled",end:end) }
                guard status == 200 else { throw ComponentAdapterError.failed }
                let page = try samples(body,from:cursor,to:next,kind:info.kind,unit:info.unit)
                count += page.count
                guard count <= 16_384 else { throw ComponentAdapterError.limit }
                for sample in page where sample.date < next || next == end {
                    let bin = min(23,Int(sample.date.timeIntervalSince(start) * 24 / span))
                    // Preserve an explicit outage even if the sensor recovers
                    // later within that bucket. Do not interpolate or zero-fill.
                    if let previous = bins[bin], previous.value == nil { continue }
                    bins[bin] = sample
                }
                cursor = next
            } catch ComponentAdapterError.limit where width > 900 && count <= 16_384 {
                width = max(900,floor(width/2))
            }
        }
        guard let check = try await current(), check == info else { throw ComponentAdapterError.conflict }
        if bins.isEmpty { return result("empty",end:end,unit:info.unit) }
        let rows: [CJ] = (0..<24).map { index in
            let instant = start.addingTimeInterval(Double(index) * span / 24).ISO8601Format()
            let short = String(instant.dropFirst(5).prefix(11)).replacingOccurrences(of:"T",with:" ")
            let value = bins[index]?.value
            var row: [String:CJ] = ["start":.string(instant),"label":.string(short + " " + (value == nil ? "—" : info.unit)),
                                    "unit":.string(info.unit),"sample":.string(bins[index]?.date.ISO8601Format() ?? "—")]
            if let value { row["value"] = .number(value) }
            return .object(row)
        }
        return result(rows.contains(where:{ $0["value"] == nil }) ? "gaps" : "ok",end:end,unit:info.unit,rows:rows)
    }
}

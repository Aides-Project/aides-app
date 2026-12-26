import AidesCore
import Foundation

/// Search and full food use different date keys and date formats. Only full
/// food has a reliable nutrient basis. Never mix label nutrients per serving
/// with USDA's standardized amounts.
enum USDAFood {
    static func identifier(_ value: CJ?) throws -> String {
        guard let id = value?.intValue, (1...Int(Int32.max)).contains(id) else {
            throw ComponentAdapterError.invalid
        }
        return String(id)
    }

    private static func text(_ value: CJ?, limit: Int = 128) -> String? {
        guard let string = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty, string.utf8.count <= limit,
              !string.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return string
    }

    private static func date(_ value: CJ?) -> String? {
        guard let raw = text(value, limit: 10) else { return nil }
        let fields: [Int]
        if raw.wholeMatch(of: /[0-9]{1,2}\/[0-9]{1,2}\/[0-9]{4}/) != nil {
            let us = raw.split(separator: "/").compactMap { Int($0) }
            fields = [us[2], us[0], us[1]]
        } else if raw.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil {
            fields = raw.split(separator: "-").compactMap { Int($0) }
        } else { return nil }
        let parts = DateComponents(year: fields[0], month: fields[1], day: fields[2])
        guard fields[0] > 0, parts.isValidDate(in: Calendar(identifier: .gregorian)) else { return nil }
        return String(format: "%04d-%02d-%02d", fields[0], fields[1], fields[2])
    }

    static func fields(_ food: CJ) throws -> [String:CJ] {
        guard let name = text(food["description"], limit: 512), let type = text(food["dataType"], limit: 64)
        else { throw ComponentAdapterError.invalid }
        var fields: [String:CJ] = [
            "name": .string(name), "dataType": .string(type), "fdcId": .string(try identifier(food["fdcId"]))
        ]
        let brand = text(food["brandName"]) ?? text(food["brandOwner"], limit: 320)
        if let brand { fields["brand"] = .string(brand) }
        if let day = date(food["publicationDate"] ?? food["publishedDate"]) { fields["published"] = .string(day) }
        return fields
    }

    private static func positive(_ value: CJ?) -> String? {
        guard case .number(let n) = value, n > 0, n <= 1_000_000 else { return nil }
        return Int(exactly: n).map { String($0) } ?? String(n)
    }

    private static func servings(_ food: CJ) -> String? {
        if let size = positive(food["servingSize"]), let unit = text(food["servingSizeUnit"], limit: 12) {
            let label = text(food["householdServingFullText"]).map { $0 + " · " } ?? ""
            return label + size + " " + unit
        }
        let portions = (food["foodPortions"]?.arrayValue ?? []).prefix(16).compactMap { row -> String? in
            guard let grams = positive(row["gramWeight"]) else { return nil }
            if let label = text(row["portionDescription"]) { return label + " · " + grams + " g" }
            guard let amount = positive(row["amount"]) else { return nil }
            let unit = text(row["measureUnit"]?["name"], limit: 32)
            let words = [unit == "undetermined" ? nil : unit, text(row["modifier"])].compactMap { $0 }
            guard !words.isEmpty else { return nil }
            return amount + " " + words.joined(separator: " ") + " · " + grams + " g"
        }
        return portions.isEmpty ? nil : portions.prefix(4).joined(separator: " / ")
    }

    static let nutrients = ["kcal", "protein", "fat", "carbs"]

    static func detail(_ food: CJ, expected: String) throws -> [String:CJ] {
        var output = try fields(food)
        guard output["fdcId"] == .string(expected) else { throw ComponentAdapterError.invalid }
        if let serving = servings(food) { output["serving"] = .string(serving) }
        switch food["dataType"]?.stringValue {
        case "Foundation", "SR Legacy", "Survey (FNDDS)": output["basis"] = .string("100 g")
        case "Branded":
            switch text(food["servingSizeUnit"])?.lowercased() {
            case "g", "gram", "grams": output["basis"] = .string("100 g")
            case "ml", "milliliter", "milliliters": output["basis"] = .string("100 mL")
            default: output["basis"] = .string("—")
            }
        default: output["basis"] = .string("—")
        }
        guard output["basis"] != .string("—") else { return output }
        let rows = food["foodNutrients"]?.arrayValue ?? []
        guard rows.count <= 2048 else { throw ComponentAdapterError.limit }
        // Accept an unambiguous value only. In particular a missing nutrient
        // (including a "not significant" label) cannot be substituted with 0.
        func amount(_ id: Int, factors: [String:Double], maximum: Double) -> Double? {
            let records = rows.filter { $0["nutrient"]?["id"]?.intValue == id }
            guard records.count == 1, let row = records.first,
                  case .number(let raw) = row["amount"], raw >= 0,
                  let unit = text(row["nutrient"]?["unitName"])?.lowercased(),
                  let factor = factors[unit], raw * factor <= maximum else { return nil }
            return raw * factor
        }
        // Prefer the single published energy, then specific and general
        // Atwater factors in that order. kJ is a fallback, never additive.
        let kcal = [1008, 2048, 2047].compactMap { amount($0, factors: ["kcal":1], maximum: 2000) }.first
            ?? amount(1062, factors: ["kj": 1 / 4.184], maximum: 2000)
        if let kcal { output["kcal"] = .number(kcal) }
        for (id, key) in [(1003, "protein"), (1004, "fat"), (1005, "carbs")] {
            if let grams = amount(id, factors: ["g":1, "mg":0.001], maximum: 200) {
                output[key] = .number(grams)
            }
        }
        return output
    }
}

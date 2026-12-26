import AidesCore
import Foundation

/// The same range projection is used for get_spreadsheet and the REST API.
/// No notes, comments, links, arbitrary formats or neighboring data are requested.
struct SheetsGrid {
    static let catalogMask = [
        "spreadsheetId","properties.title","properties.locale","properties.timeZone",
        "sheets.properties.sheetId","sheets.properties.sheetType","sheets.properties.title",
        "sheets.properties.gridProperties.rowCount","sheets.properties.gridProperties.columnCount"
    ]
    static let readMask = catalogMask + [
        "sheets.merges","sheets.protectedRanges.range","sheets.protectedRanges.protectedRangeId",
        "sheets.data.startRow","sheets.data.startColumn"
    ] + ["userEnteredValue","effectiveValue","formattedValue","userEnteredFormat.numberFormat",
         "userEnteredFormat.textFormat.bold","effectiveFormat.numberFormat"].map { "sheets.data.rowData.values." + $0 }

    static func metadata(_ root: CJ, file: String) throws -> [String:CJ] {
        guard root["spreadsheetId"] == .string(file), let properties = root["properties"],
              root["error"] == nil else { throw ComponentAdapterError.denied }
        return ["file":.string(file),"title":.string(try properties.field("title")),
                "locale":.string(try properties.field("locale")),"zone":.string(try properties.field("timeZone"))]
    }

    static func gridID(_ properties: CJ) throws -> Int {
        guard let id = (properties["sheetId"] ?? .int(0)).intValue, (0...Int(Int32.max)).contains(id) else {
            throw ComponentAdapterError.invalid
        }
        return id
    }

    static func catalog(_ root: CJ, file: String) throws -> CJ {
        var result = try metadata(root,file:file)
        guard let sheets = root["sheets"]?.arrayValue, !sheets.isEmpty, sheets.count <= 128 else {
            throw ComponentAdapterError.limit
        }
        var seen = Set<Int>()
        result["items"] = .array(try sheets.map { sheet in
            guard let props = sheet["properties"] else { throw ComponentAdapterError.invalid }
            let id = try gridID(props)
            guard seen.insert(id).inserted else { throw ComponentAdapterError.invalid }
            return .object(["sheetId":.string(String(id)), "sheet":.string(try props.field("title")),
                            "sheetType":props["sheetType"] ?? .string("GRID")])
        })
        return .object(result)
    }

    let source: CJ
    let range: SheetsRange
    let id: Int
    let blocked: Bool
    let cells: [CJ]
    let info: [String:CJ]

    init(_ root: CJ, file: String, range: SheetsRange, sheet: String, sheetID: String) throws {
        let meta = try Self.metadata(root,file:file)
        guard let sheets = root["sheets"]?.arrayValue, sheets.count == 1, let tab = sheets.first,
              let properties = tab["properties"], let name = properties["title"]?.stringValue,
              name.utf8.elementsEqual(sheet.utf8), (properties["sheetType"] ?? .string("GRID")) == .string("GRID"),
              let size = properties["gridProperties"], let rows = size["rowCount"]?.intValue,
              let columns = size["columnCount"]?.intValue, rows >= range.top + range.height,
              columns >= range.left + range.width else { throw ComponentAdapterError.conflict }
        let stable = try Self.gridID(properties)
        guard String(stable) == sheetID else { throw ComponentAdapterError.conflict }
        guard let chunks = tab["data"]?.arrayValue, chunks.count == 1, let chunk = chunks.first,
              chunk.objectValue != nil, (chunk["startRow"] ?? .int(0)) == .int(range.top),
              (chunk["startColumn"] ?? .int(0)) == .int(range.left),
              let data = (chunk["rowData"] ?? .array([])).arrayValue, data.count <= range.height,
              let protections = (tab["protectedRanges"] ?? .array([])).arrayValue,
              let merges = (tab["merges"] ?? .array([])).arrayValue else { throw ComponentAdapterError.invalid }
        var locked = false
        for area in merges + protections.map({ $0["range"] ?? .null }) {
            if (try? range.overlaps(area,id:stable)) != false { locked = true }
        }
        var cells = [CJ]()
        for index in 0..<range.height {
            let row = index < data.count ? data[index] : .object([:])
            guard row.objectValue != nil, let values = (row["values"] ?? .array([])).arrayValue,
                  values.count <= range.width, values.allSatisfy({ $0.objectValue != nil }) else {
                throw ComponentAdapterError.invalid
            }
            cells += values + Array(repeating:.object([:]),count:range.width - values.count)
        }
        self.cells = cells
        self.range = range
        source = root
        id = stable
        blocked = locked
        info = meta.merging(["sheetId":.string(sheetID),"sheet":.string(sheet),
                             "range":.string(range.a1),"blocked":.bool(locked)]) { $1 }
    }

    static func scalar(_ value: CJ?) throws -> (String,String) {
        guard let value else { return ("blank","") }
        guard let fields = value.objectValue, fields.count == 1, let (key,raw) = fields.first else {
            throw ComponentAdapterError.invalid
        }
        switch (key,raw) {
        case ("stringValue",.string(let s)): return ("text",s)
        case ("numberValue",.number(let n)):
            return ("number",String(decoding:try JSONEncoder().encode(n),as:UTF8.self))
        case ("boolValue",.bool(let b)): return ("boolean",String(b))
        case ("formulaValue",.string(let f)): return ("formula",f)
        case ("errorValue",.object): return ("error",try raw.field("type"))
        default: throw ComponentAdapterError.invalid
        }
    }

    func result(proposal: [Int:String] = [:], proof: String? = nil, verified: Bool = false) throws -> CJ {
        var result = info
        result["version"] = proof.map(CJ.string)
        result["verified"] = .bool(verified)
        result["cells"] = .array(try cells.enumerated().map { index, cell in
            let (kind,raw) = try Self.scalar(cell["userEnteredValue"])
            let (_,effective) = try Self.scalar(cell["effectiveValue"])
            let number = cell["effectiveFormat"]?["numberFormat"] ?? cell["userEnteredFormat"]?["numberFormat"]
            let pattern = number?["pattern"]?.stringValue ?? ""
            let style = cell["userEnteredFormat"]?["textFormat"]?["bold"] == .bool(true) ? "bold " : ""
            return .object(["address":.string(range.address(index)),"kind":.string(kind),
                            "raw":.string(kind == "formula" ? "" : raw),"calculated":.string(effective),
                            "formula":.string(kind == "formula" ? raw : ""),
                            "display":cell["formattedValue"] ?? .string(""),
                            "format":.string(style + pattern),"proposed":.string(proposal[index] ?? "")])
        })
        return .object(result)
    }
}

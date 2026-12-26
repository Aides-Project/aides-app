import AidesCore
import CryptoKit
import Foundation

/// The preview attests to this exact account, grant, object, input, order and
/// opaque revision. A review does not replace OperationGateway approval.
struct SlidesChange {
    private static let key = SymmetricKey(size:.bits256)
    let requests: [CJ]
    let review, slide, shape, kind, before, after: String
    let expected: [String]
    let deck: SlidesDeck
    var body: CJ {
        .object(["writeControl":.object(["requiredRevisionId":.string(deck.revision)]),
                 "requests":.array(requests)])
    }
    var preview: CJ {
        .object(["id":.string(deck.id),"title":.string(deck.title),"kind":.string(kind),
                 "slide":.string(slide),"shape":.string(shape),"before":.string(before),"after":.string(after),
                 "overflowRisk":.bool(kind == "text"),"review":.string(review)])
    }
    static let palette: [String:[Int]] = ["blue":[28,96,188],"green":[24,127,85],"amber":[237,169,41]]

    init(_ deck: SlidesDeck, input: CJ, scope: String) throws {
        guard !scope.isEmpty, !deck.revision.isEmpty, deck.revision.utf8.count <= 2048,
              let kind = input["kind"]?.stringValue, let value = input["value"]?.stringValue,
              let slide = input["slide"]?.stringValue, let shape = input["shape"]?.stringValue,
              let position = input["position"]?.intValue, (1...1000).contains(position)
        else { throw ComponentAdapterError.denied }
        self.deck = deck
        self.kind = kind
        self.shape = shape
        var expected = deck.order
        let data = try JSONEncoder().encode([scope,deck.id,deck.revision,kind,slide,shape,value,String(position)] + expected)
        let seal = Data(HMAC<SHA256>.authenticationCode(for:data,using:Self.key))
        review = seal.base64EncodedString()
        var requests = [CJ]()
        switch kind {
        case "add":
            guard slide.isEmpty, shape.isEmpty, value.isEmpty,
                  position <= expected.count + 1, expected.count < 1000 else { throw ComponentAdapterError.invalid }
            let newID = "slide_" + seal.prefix(16).map { String(format:"%02x",$0) }.joined()
            self.slide = newID
            expected.insert(newID,at:position-1)
            before = ""
            after = String(position)
            requests.append(.object(["createSlide":.object(["objectId":.string(newID),
                "insertionIndex":.int(position-1),"slideLayoutReference":.object(["predefinedLayout":.string("BLANK")])])]))
        case "move":
            self.slide = slide
            guard shape.isEmpty, value.isEmpty, let old = expected.firstIndex(of:slide),
                  position <= expected.count, old != position-1 else { throw ComponentAdapterError.invalid }
            expected.remove(at:old)
            expected.insert(slide,at:position-1)
            before = String(old+1)
            after = String(position)
            // insertionIndex is defined against the order before removal.
            requests.append(.object(["updateSlidesPosition":.object(["slideObjectIds":.array([.string(slide)]),
                "insertionIndex":.int(old < position-1 ? position : position-1)])]))
        case "text","fill":
            self.slide = slide
            let target = try Self.target(deck,slide,shape)
            after = value
            if kind == "text" {
                before = try SlidesDeck.text(target)
                guard before.utf8.count <= 1024, value.utf8.count <= 1024, value != before,
                      !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                      value.unicodeScalars.allSatisfy({ $0.value == 10 || !CharacterSet.controlCharacters.contains($0) }),
                      target["shape"]?["text"]?["textElements"]?.list.contains(where:{ $0["autoText"] != nil }) != true
                else { throw ComponentAdapterError.invalid }
                if !before.isEmpty {
                    requests.append(.object(["deleteText":.object(["objectId":.string(shape),
                        "textRange":.object(["type":.string("ALL")])])]))
                }
                requests.append(.object(["insertText":.object(["objectId":.string(shape),
                    "insertionIndex":.int(0),"text":.string(value)])]))
            } else {
                before = try Self.fill(target)
                guard let rgb = Self.palette[value], before != Self.hex(rgb) else { throw ComponentAdapterError.invalid }
                let color = CJ.object(["red":.number(Double(rgb[0])/255),"green":.number(Double(rgb[1])/255),
                                       "blue":.number(Double(rgb[2])/255)])
                let fill = CJ.object(["propertyState":.string("RENDERED"),
                    "solidFill":.object(["alpha":.int(1),"color":.object(["rgbColor":color])])])
                requests.append(.object(["updateShapeProperties":.object(["objectId":.string(shape),
                    "shapeProperties":.object(["shapeBackgroundFill":fill]),"fields":.string("shapeBackgroundFill")])]))
            }
        default: throw ComponentAdapterError.invalid
        }
        self.requests = requests
        self.expected = expected
    }

    private static func target(_ deck: SlidesDeck, _ slide: String, _ shape: String) throws -> CJ {
        guard let row = try SlidesDeck.elements(deck.selected(slide)).first(where:{ $0["objectId"] == .string(shape) }),
              row["shape"]?["shapeType"]?.stringValue != nil else { throw ComponentAdapterError.conflict }
        return row
    }

    private static func hex(_ rgb: [Int]) -> String {
        "#" + rgb.map { String(format:"%02X",$0) }.joined()
    }
    private static func fill(_ row: CJ) throws -> String {
        let bg = row["shape"]?["shapeProperties"]?["shapeBackgroundFill"]
        guard bg?["propertyState"] == .string("RENDERED"), let fill = bg?["solidFill"] else {
            return bg?["propertyState"]?.text ?? "INHERIT"
        }
        guard let color = fill["color"]?["rgbColor"] else {
            return fill["color"]?["themeColor"]?.text ?? "THEME"
        }
        let rgb = try ["red","green","blue"].map { key -> Int in
            guard case .number(let x) = color[key] ?? .int(0), (0...1).contains(x) else {
                throw ComponentAdapterError.invalid
            }
            return Int((x*255).rounded())
        }
        return hex(rgb) + ((fill["alpha"] ?? .int(1)) == .int(1) ? "" : " (translucent)")
    }

    func verify(_ latest: SlidesDeck) throws -> CJ {
        guard latest.id == deck.id, !latest.revision.isEmpty, latest.revision != deck.revision,
              latest.order == expected else { throw ComponentAdapterError.unknown }
        if kind == "text" {
            guard try SlidesDeck.text(Self.target(latest,slide,shape)).utf8.elementsEqual(after.utf8)
            else { throw ComponentAdapterError.unknown }
        } else if kind == "fill" {
            guard let rgb = Self.palette[after], try Self.fill(Self.target(latest,slide,shape)) == Self.hex(rgb)
            else { throw ComponentAdapterError.unknown }
        }
        return .object(["id":.string(deck.id),"slide":.string(slide),"shape":.string(shape),
                        "kind":.string(kind),"status":.string("verified")])
    }
}

import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatFunctionSamplerTests {
    private func request(_ y: String, x: String? = nil, lower: Double = -1, upper: Double = 1,
                         count: Double = 5) -> ComponentJSON {
        var fields: [String: ComponentJSON] = [
            "y": .string(y), "lower": .number(lower), "upper": .number(upper), "count": .number(count)
        ]
        fields["x"] = x.map(ComponentJSON.string)
        return .object(fields)
    }

    @Test func sineAndArithmeticFollowMathematicalPrecedence() throws {
        let sine = try ChatFunctionSampler.points(kind: .function, sampling: request("sin(pi * x)"))
        #expect(sine.map(\.x) == [-1, -0.5, 0, 0.5, 1])
        #expect(sine[1].y == -1 && sine[2].y == 0 && sine[3].y == 1)
        #expect(sine.allSatisfy { $0.move == nil })
        let arithmetic = try ChatFunctionSampler.points(
            kind: .function, sampling: request(" -x^2 + 2^3^2 + 2^-2 + 2.5E-1 - 10/2/5 ", count: 2))
        #expect(arithmetic.map(\.y) == [510.5, 510.5])
    }

    @Test func parameterOrderIsPreservedWhenTheCurveDoublesBack() throws {
        let circle = try ChatFunctionSampler.points(
            kind: .parametric, sampling: request("sin(t)", x: "cos(t)", lower: 0, upper: 2 * .pi, count: 65))
        #expect(circle.count == 65 && circle.allSatisfy { $0.move == nil })
        for (i, point) in circle.enumerated() {
            let x = try #require(point.x), y = try #require(point.y)
            #expect(abs(hypot(x, y) - 1) < 1e-12)
            #expect(abs(y - sin(.pi * Double(i) / 32)) < 1e-12)
        }
        #expect(circle[0].x == 1 && circle[32].x == -1 && circle[64].x == 1)
        let split = try ChatFunctionSampler.points(
            kind: .parametric, sampling: request("t", x: "1 / (t - .1)"))
        #expect(split.filter { $0.move == true }.map(\.y) == [0.5])
    }

    @Test func exactHolesAndHiddenPolesLiftThePen() throws {
        let reciprocal = try ChatFunctionSampler.points(kind: .function, sampling: request("1/x"))
        #expect(reciprocal.map(\.y) == [-1, -2, 2, 1])
        #expect(reciprocal.map(\.move) == [nil, nil, true, nil])
        for formula in ["1/(x-.137)", "1/(x-.137)^2", "(x-.137)^-2", "1/sin(x-.137)",
                        "1/(abs(x-1)-.863)", "log((x-.137)^2)", "sqrt((x-.137)^2-.001)"] {
            let points = try ChatFunctionSampler.points(kind: .function, sampling: request(formula))
            #expect(points.filter { $0.move == true }.map(\.x) == [0.5], "\(formula)")
        }
        let tangent = try ChatFunctionSampler.points(
            kind: .function, sampling: request("tan(x)", lower: -3, upper: 3, count: 7))
        #expect(tangent.filter { $0.move == true }.map(\.x) == [-1, 2])
        let partial = try ChatFunctionSampler.points(kind: .function, sampling: request("sqrt(x)"))
        #expect(partial.map(\.x) == [0, 0.5, 1])
        #expect(partial.allSatisfy { $0.move == nil })
    }

    @Test func rejectUnsupportedOrExcessiveExpressionsAndDegenerateCurves() {
        let invalid = [
            "", "NaN", "∞", "1e1000", "t", "xx", "x(x)", "1+2)", "sin(x", "x y", "x\u{0}",
            "x; alert(1)", "file:///tmp", "<script>", "sin.constructor(x)", "rand()", "sin(x,1)", "PI",
            "x ** 2", "1e+", "1e13", "1/0", "sqrt(-1)", "0^0", "exp(999)", "x * 1e12 * 100",
            String(repeating: " ", count: 512) + "x", String(repeating: "-", count: 30) + "x",
            String(repeating: "(x+", count: 24) + "x" + String(repeating: ")", count: 24),
            String(repeating: "x+", count: 99) + "1", String(repeating: "x^", count: 30) + "1"
        ]
        for expression in invalid {
            #expect(throws: (any Error).self, "\(expression.prefix(80))") {
                try ChatFunctionSampler.points(kind: .function, sampling: request(expression))
            }
        }
    }

    @Test func strictFieldsAndBounds() throws {
        let large = try ChatFunctionSampler.points(kind: .function, sampling: request("x", count: 4096))
        #expect(large.count == 4096 && large.first?.x == -1 && large.last?.x == 1)
        var fields = try #require(request("x").objectValue)
        fields["source"] = .string("ignored?")
        for (kind, value): (ChatChart.Kind, ComponentJSON) in [
            (.line, request("x")), (.function, .object(fields)), (.function, request("x", x: "x")),
            (.parametric, request("t")), (.parametric, request("x", x: "t")), (.function, .null),
            (.function, request("x", lower: 1)), (.function, request("x", lower: 2)),
            (.function, request("x", lower: -.infinity)), (.function, request("x", upper: .nan)),
            (.function, request("x", upper: 1e13)), (.function, request("x", count: 1)),
            (.function, request("x", count: 2.5)), (.function, request("x", count: 4097)),
            (.function, request("1/x", count: 2))
        ] {
            #expect(throws: (any Error).self) { try ChatFunctionSampler.points(kind: kind, sampling: value) }
        }
    }

    @Test func sampledAttachmentOnlyPublishesNumericalResults() throws {
        let payload = ComponentJSON.object([
            "kind": .string("function"), "title": .string("Example"), "sample": .bool(true),
            "sampling": request("1/(x-.137)^2")
        ])
        let attachment = try #require(ReplyAttachment.exampleChart(payload))
        let chart = try ChatChart.decode(attachment.data)
        #expect(chart.sample && chart.points.count == 5 && chart.points[3].move == true)
        let serialized = String(decoding: attachment.data, as: UTF8.self)
        #expect(!serialized.contains("sampling") && !serialized.contains("1/(x-.137)"))
    }
}

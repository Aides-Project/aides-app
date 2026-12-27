// Compile with HistoryQuery.swift. Only already installed resources are eligible.
import Foundation
import NaturalLanguage

@main struct Related {
    typealias Case = (String, [String], Int?)
    static let chinese: [Case] = [
        ("随身的电脑", ["随身的充电器换了。", "工作设备是 MacBook Pro。"], 1),
        ("下回度假住哪里", ["已订京都站附近的民宿。", "下回的购物预算需要调整。"], 0),
        ("机票收据", ["机票价格已经下降。", "航班报销凭证存在财务文件夹。"], 1),
        ("部署地点", ["服务放在悉尼机房。", "部署速度可以提升。"], 0),
        ("费用上限", ["费用类别有四种。", "预算最多三百澳元。"], 1),
        ("设备 HB-640 额定电压", ["HB-640 的电压为 12 V。", "设备 HB-641 额定电压为 19 V。"], 0),
        ("领取药品地点", ["领取文件在大厅。", "药品费用还未报销。"], nil)
    ]
    static let english: [Case] = [
        ("Where do I live?", ["Live music recordings.", "My home address is in Dublin."], 1),
        ("proof of purchase", ["A receipt is inside the box.", "Purchase price was high."], 0),
        ("return flight", ["Flight tracking is enabled.", "The inbound plane arrives at nine."], 1),
        ("expense ceiling", ["The budget is capped at three hundred dollars.", "The expense report is ready."], 0),
        ("lens ZP-45 aperture", ["lens ZP-46 aperture f/4.", "ZP-45 opens to f/2."], 1),
        ("my appointment with the vet", ["I like the vet.", "My dentist appointment is tomorrow."], nil)
    ]

    static func run(_ language: NLLanguage, _ cases: [Case]) throws {
        let start = Date()
        guard let model = NLContextualEmbedding(language: language), model.hasAvailableAssets else {
            print(language.rawValue, "unavailable")
            return
        }
        try model.load()
        defer { model.unload() }
        func vector(_ text: String) throws -> [Double] {
            let result = try model.embeddingResult(for: text, language: language)
            var total = Array(repeating: 0.0, count: model.dimension)
            result.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { v, _ in
                for i in total.indices { total[i] += v[i] }
                return true
            }
            let norm = sqrt(total.reduce(0) { $0 + $1 * $1 })
            return total.map { $0 / max(norm, 1e-12) }
        }
        _ = try vector(cases[0].0)
        print(language.rawValue, model.modelIdentifier, "load+first ms", Date().timeIntervalSince(start) * 1000)
        for pass in 1...2 {
            for semantic in [false, true] {
                let clock = Date()
                var correct = 0, wrong = 0, refused = 0
                for (i, item) in cases.enumerated() {
                    let query = HistoryQuery(item.0)
                    let pivot = semantic ? try vector(item.0) : []
                    let scores = try item.1.map { text -> Double in
                        if !semantic { return Double(query.score(text)) }
                        return try zip(pivot, vector(text)).reduce(0) { $0 + $1.0 * $1.1 }
                    }
                    let best = scores[0] >= scores[1] ? 0 : 1
                    let accept = semantic ? scores[best] >= 0.75 && abs(scores[0] - scores[1]) >= 0.03 :
                        scores[best] > 0 && scores[0] != scores[1]
                    let pick: Int? = accept ? best : nil
                    if pick == item.2 { correct += 1 }
                    else if let _ = pick { wrong += 1 }
                    if pick == nil { refused += 1 }
                    if pass == 1 { print(i, scores, pick ?? -1, item.2 ?? -1) }
                }
                print(semantic ? "embedding" : "lexical", pass, "correct", correct, "wrong", wrong,
                      "refused", refused, "ms", Date().timeIntervalSince(clock) * 1000)
            }
        }
    }

    static func main() {
        for (lang, cases) in [(NLLanguage.simplifiedChinese, chinese), (.english, english)] {
            do { try run(lang, cases) }
            catch { print(lang.rawValue, "unavailable", error) }
        }
    }
}

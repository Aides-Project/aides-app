import Foundation

/// A veto over a proposed model destination, never authorization to use it.
/// Apply to the user's original text, including in old-host client checks.
/// The host separately checks the selected range, sources and model route.
public enum CloudDeliveryRestriction {
    // Keep the definition of quoted material identical to ordinary chat.
    package static let quotedMaterialPattern = #"(?m)^\s*>[^\n]*|“[^”]*”|‘[^’]*’|「[^」]*」|『[^』]*』|《[^》]*》|"[^"]*"|(?<![A-Za-z])'(?:[^']|(?<=[A-Za-z])'(?=[A-Za-z]))*'|\x60[^\x60]*\x60"#

    public static func applies(to text: String) -> Bool {
        let outer = text.replacingOccurrences(of: quotedMaterialPattern, with: "\u{fffc}",
                                               options: .regularExpression).lowercased()
        // Bind exclusivity to a processing destination, or a prohibition
        // directly to a cloud call. Local currency, delivery, production and
        // "don't contact the supplier" say nothing about the model route.
        let local = #"(?:本地|本机|这台(?:设备|电脑))"#
        let exclusive = #"(?:只|仅)(?:能|可|限|允许)?\s*(?:在|由|用|使用|通过|交给)?\s*"#
        let compute = #"(?:处理|分析|阅读|查看|使用|运行|核对|计算|比较|对比|完成)"#
        let cloud = #"(?:云(?:端|上)(?:模型|服务)?|云(?:模型|服务)|云(?=[，。！？,;.!?；\s]|$))"#
        let deny = #"(?:请勿|不要|禁止|不许|不准|不得|别|不能|不可|不再|避免)\s*(?:再)?\s*"#
        let call = #"(?:请求|调用|联系|交给|发往|发送?[到给]?|传[到给]?|上传[到至]?|用|使用)"#
        let model = #"(?:local|on-device|offline) model"#
        let machine = #"(?:on (?:my|this|the current) (?:mac|computer|device|machine))"#
        let onDevice = #"(?:locally|\#(machine)|(?:with|using|in) (?:a |an |the )?\#(model))"#
        let constraints = [
            #"\#(exclusive)\#(local)\s*(?:(?:的)?模型|(?:来|进行)?\s*\#(compute))"#,
            #"\#(deny)(?:外发(?=[，。！？,;.!?；\n]|$)|\#(call)\s*\#(cloud))"#,
            #"\b(?:only (?:use|using)|(?:use|using) only)\s+(?:a |an |the |my |this )?\#(model)\b"#,
            #"\b(?:use|using) (?:a |an |the |my |this )?\#(model) only\b"#,
            #"\b(?:keep|leave)\s+[^.!?;\n]{0,96}?\b(?:passages?|materials?|text|messages?|documents?|offers?|quotes?|data|information|it|this|these)\s+(?:\#(machine)|local(?:ly)?(?=\s*[,;.!?\n]|$))\b"#,
            #"\b(?:process|analy[sz]e|compare|review|run)\b[^.!?;\n]{0,96}?\bonly\s+\#(onDevice)\b"#,
            #"\b(?:only (?:process|analy[sz]e|compare|review|run)\b[^.!?;\n]{0,96}?\s+\#(onDevice)|\#(onDevice) only)\b"#,
            #"\b(?:do not|don['’]t|never|must not|cannot)\s+(?:(?:ask|request|use|contact|call|invoke|query)|(?:send|pass|upload|forward|transmit)(?: (?:it|this|these|anything))? to)\s+(?:any |the |a )?(?:cloud|remote model|external model)\b"#
        ]
        return constraints.contains { outer.range(of: $0, options: .regularExpression) != nil }
    }
}

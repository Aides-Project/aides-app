import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HistoryPrecisionTests {
    @Test func onlyActualIdentifiersHaveIdentifierWeight() {
        for term in ["一个","一下","周二","七月","first-aid","2024-11-21","12:30"] {
            let score = HistoryQuery(term).score(term)
            #expect(score > 0 && score < 512, "\(term) scored \(score)")
        }
        let search = HistoryQuery("找一下入口标志 ＲＡ－１９７")
        #expect(search.score("入口是 RA-197") >= 512)
        #expect(search.score("找一下外卖") < 512)
        #expect(search.score("ra-197b") == 0)
        #expect(HistoryQuery("甲").score("甲板") > 0)
        #expect(HistoryQuery("行程 西区a4的通知").score("A4") >= 512)
        #expect(HistoryQuery("T83").score("T83"+String(repeating:"x",count:150)) == 0)
        #expect(HistoryQuery("查一下备件号 ST17").score("ST17") > HistoryQuery("查一下备件号 ST17").score("查一下待办"))
    }

    @Test func aGapRequiresAnIndependentlyNamedSubject() {
        let topic = "纸张代号"
        let value = "本项目的纸张代号更正为 WX18。"
        #expect(!TaskContext.namesFact("本项目的预算是多少？",topic:topic,value:value))
        #expect(TaskContext.namesFact("本项目的纸张代号是什么？",topic:topic,value:value))
        #expect(TaskContext.namesFact("查 WX18",topic:topic,value:value))
        #expect(!TaskContext.namesFact("What is the project code?",topic:"Schedule",value:"The project is due."))
    }
}

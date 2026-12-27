import AidesCore
import Testing
@testable import AidesServer

struct CanvasRevisionFallbackTests {
    @Test func titleAndSummaryRemainLiteralAndSeparateFromTheHostVersion() {
        let work = CanvasWork(title: "A · B", purpose: "Synthetic", summary: "x · y\nNext",
                              interaction: "Select", controls: [], initialState: .object([:]), script: "private")
        for (chinese, heading) in [(true, "交互画布第 12 版"), (false, "Interactive canvas v12")] {
            #expect(work.revisionFallback(revision: 12, chinese: chinese) == heading + "\nA · B\nx · y\nNext")
        }
    }
}

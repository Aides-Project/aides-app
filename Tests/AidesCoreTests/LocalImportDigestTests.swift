import AidesCore
import Foundation
import Testing

struct LocalImportDigestTests {
    @Test func canonicalLowercaseDigestIncludesLeadingZeroNibbles() {
        #expect(LocalImport.digest(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(LocalImport.digest(Data(UInt8.min...UInt8.max)) ==
                "40aff2e9d2d8922e47afd4648e6967497158785fbd1da870e7110266bf944880")
        let text = "桥×𝟚\n" + String(repeating: "YZ", count: 2048)
        #expect(LocalImport.digest(Data(text.utf8)) ==
                "ee2a14ea95810ef66d6fd3472731bb400c07ba120b2b2dda720c38929b3746bf")
    }
}

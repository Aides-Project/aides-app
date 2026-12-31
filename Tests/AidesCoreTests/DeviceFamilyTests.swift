import AidesCore
import Foundation
import Testing

struct DeviceFamilyTests {
    @Test func productAndModelIdentifiersUseOnlyKnownFamilies() throws {
        let cases: [(DeviceDescription.Family, [String])] = [
            (.mini, ["Mac mini", "Macmini9,1", "Mac14,12\0", "Mac16,11", "Mac17,16", "Mac18,5"]),
            (.studio, ["Mac Studio", "MacStudio", "Mac13,2", "Mac14,13", "Mac14,14", "Mac17,14\0"]),
            (.iMac, ["iMacPro1,1", "Mac16,3", "Mac18,4"]),
            (.book, ["MacBookAir10,1", "MacBook Pro", "MacBook Neo", "Mac14,15", "Mac18,1"]),
            (.pro, ["MacPro7,1", "Mac Pro", "Mac14,8"]),
            (.mac, ["Mac", "", "Mac14,120", "Mac16,9x", "Mac99,8", "VirtualMac2,1"])
        ]
        for (family, identifiers) in cases {
            for id in identifiers {
                let description = DeviceDescription(family: DeviceDescription.normalize(id))
                #expect(description.family == family, "\(id)")
                let data = try JSONEncoder().encode(description)
                let fields = try JSONDecoder().decode([String: String].self, from: data)
                #expect(fields == ["family": family.rawValue, "platform": "macOS"])
            }
        }
    }
}

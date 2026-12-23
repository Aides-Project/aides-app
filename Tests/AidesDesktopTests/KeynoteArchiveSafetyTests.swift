import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

enum SyntheticKeynote {
    /// Flat archive members for the safety filter. Not a displayable document.
    static func members(showFlags: [UInt8] = [72, 0, 144, 1, 0], showID: UInt8 = 2,
                        other: [UInt8] = []) -> [String: Data] {
        let show: [UInt8] = [18, 2, 8, 3, 26, 0, 34, 0, 42, 2, 8, 4] + showFlags
        let document = record(1, type: [1], body: [18, 2, 8, 2, 26, 0])
        let content = record(showID, type: [2], body: show)
        return [
            "Index/Document.iwa": frame(document + content),
            "Index/Metadata.iwa": frame(record(3, type: [250, 85])),
            "Index/MasterSlide-4.iwa": frame(record(4, type: [5])),
            "Index/Slide-5.iwa": frame(record(5, type: [5]) + other),
            "Metadata/Properties.plist": Data("<plist version=\"1.0\"><dict/></plist>".utf8)
        ]
    }

    static func record(_ id: UInt8, type: [UInt8], body: [UInt8] = []) -> [UInt8] {
        let info = [UInt8(8)] + type + [24, UInt8(body.count)]
        return [UInt8(4 + info.count), 8, id, 18, UInt8(info.count)] + info + body
    }

    static func frame(_ bytes: [UInt8]) -> Data {
        precondition((1...60).contains(bytes.count))
        return Data([0, UInt8(bytes.count + 2), 0, 0, UInt8(bytes.count), UInt8((bytes.count - 1) * 4)] + bytes)
    }
}

struct KeynoteArchiveSafetyTests {
    @Test func manualOnly() throws {
        try KeynoteArchiveSafety.validate(SyntheticKeynote.members())
        try KeynoteArchiveSafety.validate(SyntheticKeynote.members(showFlags: []))
        for flags: [UInt8] in [[144, 1, 1], [72, 1], [160, 1, 1], [72, 3], [120, 1], [64, 1], [138, 1, 0], [58, 0],
                               [144, 1, 1, 144, 1, 0], [146, 1, 0], [144, 1, 128]] {
            #expect(throws: AppleFailure.self) { try KeynoteArchiveSafety.validate(SyntheticKeynote.members(showFlags: flags)) }
        }
    }

    @Test func rejectMoviesAndRecordingsAnywhere() {
        for type: [UInt8] in [[16], [17], [18], [21], [191, 23], [2]] {
            let extra = SyntheticKeynote.record(6, type: type)
            #expect(throws: AppleFailure.self) { try KeynoteArchiveSafety.validate(SyntheticKeynote.members(other: extra)) }
        }
    }

    @Test func rejectMismatchPatchDuplicateMissingAndBrokenBlocks() throws {
        #expect(throws: AppleFailure.self) { try KeynoteArchiveSafety.validate([:]) }
        #expect(throws: AppleFailure.self) { try KeynoteArchiveSafety.validate(SyntheticKeynote.members(showID: 7)) }
        let duplicate = SyntheticKeynote.record(2, type: [5])
        #expect(throws: AppleFailure.self) { try KeynoteArchiveSafety.validate(SyntheticKeynote.members(other: duplicate)) }
        var sample = SyntheticKeynote.members()
        let source = try #require(sample["Index/Document.iwa"])
        for length in 0..<source.count {
            sample["Index/Document.iwa"] = source.prefix(length)
            #expect(throws: AppleFailure.self) { try KeynoteArchiveSafety.validate(sample) }
        }
        for malformed: [UInt8] in [[0, 3, 0, 0, 4, 1, 0], [0, 4, 0, 0, 2, 6, 1, 0],
                                   [0, 5, 0, 0, 255, 255, 255, 255, 1]] {
            sample["Index/Document.iwa"] = Data(malformed)
            #expect(throws: AppleFailure.self) { try KeynoteArchiveSafety.validate(sample) }
        }
    }

    @Test func snappyCopyWithinABlock() throws {
        var sample = SyntheticKeynote.members()
        var block = SyntheticKeynote.frame(SyntheticKeynote.record(5, type: [5], body: [0, 0, 0, 0, 0]))
        block[1] -= 2
        block[5] -= 16
        block.removeLast(4)
        block.append(contentsOf: [1, 1])
        sample["Index/Slide-5.iwa"] = block
        try KeynoteArchiveSafety.validate(sample)
    }
}

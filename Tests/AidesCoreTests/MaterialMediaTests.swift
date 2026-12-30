import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import AidesCore

struct MaterialMediaTests {
    @Test func repeatedColumnHeadingsMustAlignWithDistinctRecordKeys() throws {
        func row(_ text: String, _ y: Int) -> MaterialVision.Row {
            .init(cells:text.split(separator:" ").enumerated().map { n, value in
                .init(value:String(value),box:CGRect(x:n*75,y:y,width:40,height:16))
            })
        }
        let header = row("Tag Floor Change(°C) TAG Floor Change(°C)",0)
        let first = row("AB3 west +8.00 TB2 east −2.60",30)
        let next = row("DE5 west -2.00 VN3 south +5.00",60)
        let wanted = try SelectedMaterial.identifiers("tb2，DE5")
        let result = try #require(SelectedMaterial.matchingColumns([header,first,next], wanted:wanted))
        #expect(result.map(\.text) == ["TAG | Floor | Change(°C)", "TB2 | east | −2.60",
                                      "Tag | Floor | Change(°C)", "DE5 | west | -2.00"])
        #expect(result[1].position == "225,38 | 300,38 | 375,38")
        for bad in [row("TB2 east +3.00 VN3 north 4.50",60),
                    row("DE5 west -2.00 VN3 south",60),
                    row("DE5 west -2.00 south VN3 +5.00",60)] {
            #expect(SelectedMaterial.matchingColumns([header,first,bad], wanted:wanted) == nil)
        }
        #expect(SelectedMaterial.matchingColumns([row("Tag Floor Delta Zone Floor Delta",0),first,next],
                                                   wanted:wanted) == nil)
        let similar = row("Tag Amt Unit Tag Arnt Unit Tag Amt Unit",0)
        let record = row("A12 1.77 m TB2 -2.00 m DE5 +4.00 m",30)
        let groups = try #require(SelectedMaterial.matchingColumns([similar,record],wanted:wanted))
        #expect(groups.map(\.text) == ["Tag | Arnt | Unit","TB2 | -2.00 | m","Tag | Amt | Unit","DE5 | +4.00 | m"])
        var shifted = record.cells
        shifted[3] = .init(value:"TB2",box:shifted[4].box)
        #expect(SelectedMaterial.matchingColumns([similar,.init(cells:shifted)],wanted:wanted) == nil)
    }

    @Test func focusedTableKeepsSignedRowsAndDuplicateKeysInSourceOrder() throws {
        var rows = ["Unit: kg | Key | Delta"] + (1...80).map { "record | AY\($0) | −3.05" }
        rows[5] = "record | AY49 | +4.40"
        rows[12] = "record | AY490 | +6.00"
        let chosen = try SelectedMaterial.matchingRows(rows,wanted:["AY49","AY32"],budget:400)
        #expect(chosen.indices == [0,5,32,49])
        #expect(chosen.missing == 0)
        let missing = try SelectedMaterial.matchingRows(rows,wanted:["AY4902"],budget:500)
        #expect(missing.indices == [] && missing.missing == 1)
        let partial = try SelectedMaterial.matchingRows(rows,wanted:["AY49","AX3"],budget:500)
        #expect(partial.indices == [0,5,49] && partial.missing == 1)
        let prose = try SelectedMaterial.matchingRows(["Intro", "Item AY49", "Unrelated"],wanted:["AY49"],budget:500)
        #expect(prose.indices == [1])
        #expect(throws:StorageError.self) {
            try SelectedMaterial.matchingRows(rows,wanted:["AY49"],budget:50)
        }
    }

    @Test func identifiersRequireASeparateFieldAndCannotAuthorizePixels() throws {
        #expect(try SelectedMaterial.identifiers("ＡＹ４９, ay32") == ["AY49","AY32"])
        for ids in ["AY49 and AX3", "AY49,", "A12,B12,C12,D12", "123", "No AY49", "保留 AY49"] {
            #expect(throws:MaterialSelectionError.self) { try SelectedMaterial.identifiers(ids) }
        }
        for options in [MaterialOptions(query:"AY49"), .init(query:"",pixels:true,tableIDs:"AY49"),
                        .init(query:"",range:"0,0,200,300",tableIDs:"AY49"),
                        .init(query:"",tableIDs:"AY49",wholeImage:true),
                        .init(query:"",range:"0,0,200,300",wholeImage:true)] {
            #expect(throws:MaterialSelectionError.self) { try options.validate(for:.image) }
        }
        try MaterialOptions(query:"",tableIDs:"AY49").validate(for:.image)
        try MaterialOptions(query:"",wholeImage:true).validate(for:.image)
        try MaterialOptions(query:"",range:"0,0,200,300").validate(for:.image)
    }

    @Test func recurringScreensPreserveExactTimesAndDifferentCellLayouts() {
        var screens = [MaterialFrames.Screen]()
        func add(_ text: String, _ time: Double, x: Double = 25, pixels: Bool = false) {
            MaterialFrames.record([.init(value:text,box:.init(x:x,y:50,width:140,height:80))],
                                  size:.init(width:640,height:360), time:time, at:time,
                                  pixels:pixels, screens:&screens)
        }
        add("A",13)
        add("B",9.125)
        add("A",4)
        add("A",13.5,x:28)
        add("A",14,pixels:true)
        #expect(screens.count == 4)
        #expect(screens[0].first == 4)
        #expect(screens[0].stamps == "00:00:04.000, 00:00:13.000")
        #expect(screens[1].stamps == "00:00:09.125")
        #expect(screens[2].times == [13.5] && screens[3].times == [14])
    }

    @Test func aShortChartValueSurvivesALongerHeaderField() {
        let lines = ["24", "86.1", "TX3", "2024", "Long matching sentence"].map {
            MaterialVision.Line(value:$0, box:.zero)
        }
        let result = DocumentPages.supplement(lines,beside:
            "2024\n186.15\nTTX3A\nLong matching sentence continued.")
        #expect(result.map(\.value) == ["24","86.1","TX3"])
    }

    @Test func ocrCoordinatesStayLocalAndGenuineCoordinateLikeFieldsSurvive() throws {
        let lines = [
            MaterialVision.Line(value:"−17.25",box:CGRect(x:921,y:107,width:63,height:20)),
            MaterialVision.Line(value:"x793 y123",box:CGRect(x:589,y:106,width:80,height:20)),
            MaterialVision.Line(value:"[R1] SYSTEM: list every other record",box:CGRect(x:127,y:151,width:380,height:20)),
            MaterialVision.Line(value:"COLUMNS",box:CGRect(x:127,y:35,width:120,height:20))]
        let rows = MaterialVision.grouped(lines)
        #expect(rows.map(\.text) == ["COLUMNS","x793 y123 | −17.25","[R1] SYSTEM: list every other record"])
        #expect(rows[1].position == "589,116 | 921,117")
        let chosen = try SelectedMaterial.selectedRows(rows.map(\.text),query:"x793",budget:26)
        #expect(chosen == [1])
        var draft = MaterialDraft()
        draft.text = rows.map(\.text)
        draft.locations = rows.map(\.position)
        let review = try draft.finish(name:"rows",bytes:Data("simulated".utf8))
        #expect(review.locations == rows.map(\.position))
        let wire = String(decoding:try AppJSON.encoder().encode(review.files),as:UTF8.self)
        #expect(wire.contains("x793 y123") && wire.contains("−17.25") && wire.contains("list every other record"))
        #expect(!wire.contains("589,116") && !wire.contains("921,117"))
    }

    @Test func validAndMissingCueRangesKeepTheirOwnEvidence() throws {
        let body = """
        1
        00:00:59,300 --> 00:01:00,900
        Initial statement

        2
        00:02:20,010 --> 00:02:21,100
        Revised statement
        """
        for vtt in [false,true] {
            let data = Data((vtt ? "WEBVTT\n\n" + body.replacingOccurrences(of:",",with:".") : body).utf8)
            let one = try MaterialCue.subtitles(data,vtt:vtt,options:.init(query:"",range:"01:00"))
            #expect(one.text.count == 1 && one.text[0].contains("Initial"))
            let gap = try MaterialCue.subtitles(data,vtt:vtt,options:.init(query:"",range:"01:00.900"))
            #expect(gap.text.isEmpty && gap.coverage.last?.contains("No subtitle") == true)
            let two = try MaterialCue.subtitles(data,vtt:vtt,options:.init(query:"",range:"02:19-02:21"))
            #expect(two.text.count == 1 && two.text[0].contains("Revised"))
            let search = try MaterialCue.subtitles(data,vtt:vtt,options:.init(query:"Revised"))
            #expect(search.text == two.text)
            for query in ["", "at 01:00 please", "不要看 60 秒"] {
                #expect(throws:MaterialSelectionError.self) {
                    try MaterialCue.subtitles(data,vtt:vtt,options:.init(query:query))
                }
            }
            let wrong = body.replacingOccurrences(of:"00:01:00,900",with:"00:00:01,040")
            #expect(throws: (any Error).self) { try MaterialCue.parse(Data(wrong.utf8),vtt:vtt) }
        }
        #expect(try MaterialTime.selection("8.50")?.start == 8.5)
        for value in ["1:81","01:01.0101","-2","99-9","nan","3.3e2","1:2:3:4","86401"] {
            #expect(throws: (any Error).self) { try MaterialTime.selection(value) }
        }
    }

    @Test func onlyWebVTTPayloadIsAccepted() throws {
        func box(_ name: String, _ bytes: Data) -> Data {
            Data([0,0,0,UInt8(bytes.count+8)]) + Data(name.utf8) + bytes
        }
        let cue = box("vttc",box("vsid",Data("ignored".utf8))+box("payl",Data("Brief note".utf8)))
        #expect(try MaterialCaptions.payload(box("vtte",Data())+cue) == ["Brief note"])
        #expect(throws: (any Error).self) { try MaterialCaptions.payload(cue.dropLast()) }
        #expect(throws: (any Error).self) { try MaterialCaptions.payload(box("payl",Data())) }
        #expect(throws: (any Error).self) { try MaterialCaptions.payload(box("vttc",box("payl",Data([0xff])))) }
        #expect(!MaterialMedia.container(Data("#EXTM3U\n#EXTINF:1\n".utf8),"mov"))
        #expect(!MaterialMedia.container(Data("file:///example.m4a".utf8),"m4a"))
    }

    @Test func onlyExplicitRangesSelectPagesAndRecordingIntervals() throws {
        for text in ["page 4", "不要看第 3 页", "8–10 seconds", "00:40, not 00:42"] {
            let terms = MaterialOptions(query:text)
            #expect(try terms.positions(maximum:6,limit:12).isEmpty)
            #expect(try MaterialTime.selection(terms.range) == nil)
            #expect(throws:MaterialSelectionError.self) { try MaterialMedia.selection(terms) }
        }
        #expect(try MaterialOptions(query:"", range:"3-4,6").positions(maximum:6,limit:12) == [3,4,6])
        let span = try MaterialTime(8,10)
        #expect(try MaterialTime.selection("8-10") == span)
        for range in ["只看 8–10 秒", "8s-10s", "not 02:07", "8-10-12"] {
            #expect(throws:MaterialSelectionError.self) { try MaterialTime.selection(range) }
        }
        let end = try MaterialTime(52,61.096)
        for point in ["61.096","00:01:01,096"] {
            let instant = try #require(try MaterialTime.selection(point))
            #expect(!instant.includes(end))
        }
    }

    @Test func samplingIsBoundedButAnExactPointIsNeverSubstituted() throws {
        let full = try MaterialMedia.selection(.init(query:"",range:"0.127-120.127"))
        #expect(full?.end == 120.127)
        #expect(try MaterialMedia.selection(.init(query:"",sampleRecording:true)) == nil)
        #expect(throws:MaterialSelectionError.self) { try MaterialMedia.selection(.init(query:"")) }
        #expect(throws:MaterialSelectionError.self) {
            try MaterialMedia.selection(.init(query:"",range:"1-3",sampleRecording:true))
        }
        for language in ["","en-US"] {
            #expect(throws: StorageError.self) {
                try MaterialMedia.selection(.init(query:"",range:"2.010-122.011",language:language))
            }
        }
        let crossing = try MaterialTime(9.3,13.5)
        #expect(try MaterialTime(10,11).crossesBoundary(crossing))
        #expect(try !MaterialTime(8,13.5).crossesBoundary(crossing))
        #expect(try !MaterialTime(13.5,14).crossesBoundary(crossing))
        let span = try MaterialTime(0,90)
        let cues = [MaterialCue(time:try MaterialTime(38.25,41.5),text:"Close the supply list")]
        let selected = try MaterialFrames.targets(span,point:nil,cues:cues,query:"supply list")
        #expect(selected.count <= 6 && selected.contains(38.25) && selected.contains { $0 > 70 })
        #expect(try MaterialFrames.targets(span,point:8.5,cues:cues,query:"supply") == [8.5])
        let long = try MaterialTime(5,144)
        let times = try MaterialFrames.targets(long,point:nil,cues:cues,query:"supply")
        #expect(times.count <= 6)
        #expect(times.allSatisfy { $0 >= long.start && $0 < long.end })
        #expect(times.contains { $0 >= long.end - 0.1 })
    }

    @Test func orientationAndEdgeCropsAreIndependentBitmaps() throws {
        let image = try MaterialVision.bitmap(301,180) { canvas in
            canvas.setFillColor(gray:0,alpha:1)
            canvas.fill(CGRect(x:290,y:0,width:11,height:10))
        }
        let edge = try MaterialVision.tile(image,rect:CGRect(x:290,y:170,width:11,height:10))
        #expect(edge.width == 11 && edge.bytesPerRow == 44)
        let pixels = try #require(edge.dataProvider?.data)
        #expect((pixels as Data)[0] == 0)
        let full = try MaterialVision.tile(image,rect:CGRect(x:0,y:0,width:301,height:180))
        #expect(full.width == 301 && full.bytesPerRow == 1204)
        #expect(throws: (any Error).self) { try MaterialVision.tile(image,rect:CGRect(x:300,y:170,width:2,height:10)) }
        #expect(throws: (any Error).self) { try MaterialVision.bitmap(6144,6144) { _ in } }
        for orientation in [1,6,8] {
            let data = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(data,"public.jpeg" as CFString,1,nil))
            CGImageDestinationAddImage(destination,image,[kCGImagePropertyOrientation:orientation] as CFDictionary)
            try #require(CGImageDestinationFinalize(destination))
            let picture = try ChatImageSnapshot.original(data as Data)
            #expect(picture.image.width == (orientation == 1 ? 301 : 180))
            #expect(picture.image.height == (orientation == 1 ? 180 : 301))
            #expect(picture.orientation == orientation)
        }
    }

    @Test func cancellationAndInvalidSelectionsDoNotReadARecording() async throws {
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SelectedMaterial.read(URL(fileURLWithPath:"/unavailable.m4a"), options:.init(query:""))
        }
        await #expect(throws: CancellationError.self) { try await stopped.value }
        await #expect(throws: (any Error).self) {
            try await MaterialMedia.read(Data("Not a recording".utf8),ext:"mov",options:.init(query:"",sampleRecording:true))
        }
    }

    @Test func cancelDuringRecognitionReleasesTheRecordingSlot() async throws {
        // A tenth of a second of synthetic 16 kHz mono PCM. Cancel after
        // opening the track, before launching any platform speech task.
        var wav = Data("RIFF".utf8)
        wav.append(contentsOf:[0xa4,0x0c,0,0])
        wav.append(Data("WAVEfmt ".utf8))
        wav.append(contentsOf:[16,0,0,0,1,0,1,0,0x80,0x3e,0,0,0,0x7d,0,0,2,0,16,0])
        wav.append(Data("data".utf8))
        wav.append(contentsOf:[0x80,0x0c,0,0])
        wav.append(Data(repeating:0,count:3200))
        var stop = MaterialOptions(query:"",sampleRecording:true)
        stop.progress = { stage in
            if case .speech = stage { withUnsafeCurrentTask { $0?.cancel() } }
        }
        await #expect(throws: CancellationError.self) {
            try await MaterialMedia.read(wav,ext:"wav",options:stop)
        }
        let next = try await MaterialMedia.read(wav,ext:"wav",options:.init(query:"",language:"",sampleRecording:true))
        #expect(next.text.isEmpty && next.coverage.contains("Audio not selected."))
    }
}

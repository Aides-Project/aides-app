import AidesCore
import Foundation
import Testing

struct RemoteEditTransferTests {
    typealias Part = RemoteEditFragment

    @Test func fixedFramesAndExactBytesAcrossBoundaries() throws {
        for count in [Part.size + 1, 2 * Part.size, Part.limit] {
            let job = UUID(), data = Data(repeating: 255, count: count)
            let source = try Part.Source(job: job, data: data)
            let first = try source.fragment(at: 0)
            #expect(try JSONEncoder().encode(first).count < 1_900_000)
            var receiver = try Part.Receiver(first, job: job)
            var complete: Data?
            while receiver.offset < count {
                #expect(complete == nil)
                complete = try receiver.append(source.fragment(at: receiver.offset))
            }
            #expect(complete == data)
            #expect(throws: Part.Failure.self) { try receiver.append(first) }
        }
    }

    @Test func rejectOversizeReorderedWrongJobChangedDigestAndDamagedFinal() throws {
        let job = UUID(), data = Data(repeating: 70, count: 2 * Part.size + 1)
        for size in [Part.size, Part.limit + 1] {
            #expect(throws: Part.Failure.self) { try Part.Source(job: job, data: Data(count: size)) }
        }
        let source = try Part.Source(job: job, data: data)
        let other = try Part.Source(job: job, data: Data(count: data.count))
        let first = try source.fragment(at: 0)
        #expect(throws: Part.Failure.self) { try Part.Receiver(first, job: UUID()) }
        #expect(throws: Part.Failure.self) { try source.fragment(at: Int.max) }
        var receiver = try Part.Receiver(first, job: job)
        #expect(throws: Part.Failure.self) { try receiver.append(first) }
        #expect(throws: Part.Failure.self) { try receiver.append(try source.fragment(at: Part.size * 2)) }
        #expect(throws: Part.Failure.self) { try receiver.append(try other.fragment(at: Part.size)) }
        #expect(try receiver.append(source.fragment(at: Part.size)) == nil)
        let last = try source.fragment(at: receiver.offset)
        let damaged = try JSONEncoder().encode(last)
        let tampered = String(decoding: damaged, as: UTF8.self).replacingOccurrences(of: "Rg==", with: "AA==")
        let corrupt = try JSONDecoder().decode(Part.self, from: Data(tampered.utf8))
        #expect(throws: Part.Failure.self) { try receiver.append(corrupt) }
    }
}

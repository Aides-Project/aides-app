import Foundation

/// A plain-text stream, never a terminal emulator. Keep parser state across PTY
/// reads, including split OSC/DCS payloads and the trailing bytes of a scalar.
struct TerminalOutput {
    static let frameBytes = 6_000
    private enum State { case text, escape, csi, payload, terminator }
    private var state: State = .text
    private var lastWasReturn = false
    private var partial: [UInt8] = []
    private var pending = Data()
    private var overflow = false
    private let capacity: Int

    init(capacity: Int = 512 * 1024) { self.capacity = capacity }

    var hasOutput: Bool { !pending.isEmpty || overflow }

    mutating func append(_ bytes: ArraySlice<UInt8>) {
        var data = partial
        data.append(contentsOf: bytes)
        let end = Self.completePrefix(in: data)
        partial = Array(data[end...])
        consume(String(decoding: data[..<end], as: UTF8.self))
    }

    private static func completePrefix(in bytes: [UInt8]) -> Int {
        guard let last = bytes.last, last >= 0x80 else { return bytes.count }
        var start = bytes.count - 1
        while start > 0 && bytes[start] & 0xc0 == 0x80 && bytes.count - start < 4 { start -= 1 }
        let lead = bytes[start]
        let size = switch lead {
        case 0xc2...0xdf: 2
        case 0xe0...0xef: 3
        case 0xf0...0xf4: 4
        default: 1
        }
        return bytes.count - start < size ? start : bytes.count
    }

    mutating func finish() {
        if !partial.isEmpty { consume(String(decoding: partial, as: UTF8.self)) }
        partial.removeAll()
    }

    private mutating func consume(_ text: String) {
        var visible = String.UnicodeScalarView()
        for ch in text.unicodeScalars {
            let value = ch.value
            switch state {
            case .text:
                defer { lastWasReturn = value == 13 }
                switch value {
                case 27: state = .escape
                case 0x9b: state = .csi
                case 0x90, 0x98, 0x9d...0x9f: state = .payload
                case 13: visible.append("\n")
                case 10: if !lastWasReturn { visible.append(ch) }
                case 9: visible.append(ch)
                case 0...31, 127...159, 0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069: break
                default: visible.append(ch)
                }
            case .escape:
                switch value {
                case 91: state = .csi
                case 80, 88, 93...95: state = .payload
                case 0x20...0x2f, 27: break
                default: state = .text
                }
            case .csi:
                if value == 27 { state = .escape }
                else if value >= 0x40 { state = .text }
            case .payload, .terminator:
                if value == 7 || value == 0x9c || (state == .terminator && value == 92) { state = .text }
                else { state = value == 27 ? .terminator : .payload }
            }
        }
        let part = String(visible)
        if !overflow && pending.count + part.utf8.count <= capacity {
            pending.append(contentsOf: part.utf8)
        } else if !part.isEmpty {
            // Never silently join the prefix and suffix across a lost region.
            overflow = true
        }
    }

    mutating func take() -> (text: String, truncated: Bool) {
        let start = pending.startIndex
        var end = start + min(Self.frameBytes, pending.count)
        while end < pending.endIndex && pending[end] & 0xc0 == 0x80 { end -= 1 }
        let text = String(decoding: pending[start..<end], as: UTF8.self)
        pending.removeFirst(end - start)
        let truncated = hasOutput
        if pending.isEmpty { overflow = false }
        return (text, truncated)
    }
}

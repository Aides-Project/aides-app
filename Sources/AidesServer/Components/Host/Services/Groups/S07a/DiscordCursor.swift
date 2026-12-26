import AidesCore
import Foundation

/// Resume state is host-private and bounded. The URL can only name a Discord
/// gateway host. The scheme, path, API version and encoding are fixed here.
struct DiscordCursor: Sendable {
    let session: String
    var sequence: Int
    let host: String

    init?(session: String, sequence: Int, url: String) {
        guard session.wholeMatch(of: /[a-zA-Z0-9_-]{1,128}/) != nil,
              (0...9_007_199_254_740_991).contains(sequence),
              let match = url.wholeMatch(of: #/wss://(gateway(?:-[a-z0-9-]{1,48})?\.discord\.gg)/?/#)
        else { return nil }
        self.session = session
        self.sequence = sequence
        self.host = String(match.1)
    }

    init?(_ saved: BotCheckpoint) {
        guard let value = saved.value, value.utf8.count <= 256 else { return nil }
        let parts = value.components(separatedBy: "|")
        guard parts.count == 3, let sequence = Int(parts[1]), String(sequence) == parts[1] else { return nil }
        self.init(session: parts[0], sequence: sequence, url: "wss://" + parts[2])
    }

    func checkpoint(gap: Bool) -> BotCheckpoint {
        .init(value: "\(session)|\(sequence)|\(host)", gap: gap)
    }
}

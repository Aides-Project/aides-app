import AidesCore
import Foundation

extension AidesService {
    /// Owned by the workspace service, independent of any paired device and
    /// its connection lifetime. The initial sweep runs before opening sockets.
    func monitorBotChannels() async {
        await store.observingWrites { writes in
            await botPump.run(writes: writes, active: {
                try await BotChannel.active(host: host, store: store)
            }, prune: {
                try await BotChannel.prune(host: host, store: store)
            }, consume: { account in
                try await BotChannel.consume(host: host, store: store, account: account) { receiver in
                    try await BotPump.connect(status: { try await receiver.status($0) }) {
                        try await receiver.check()
                        switch account.entry {
                        case "discord": try await GroupS07a.receive(receiver)
                        case "telegram": try await GroupS07b.receive(receiver)
                        default: throw BotPumpFailure.paused
                        }
                    }
                }
            })
        }
    }
}

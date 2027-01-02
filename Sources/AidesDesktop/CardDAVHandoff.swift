import AidesCore
import SwiftUI

/// A View-only, in-memory bridge from the first approval to the recipient picker.
struct CardDAVOffer {
    private let session: ChatSession
    private(set) var read: CardDAVRead

    @MainActor
    init?(workspace: Workspace, client: ComponentClient, binding: ComponentJSON, action: ComponentJSON,
          row: ComponentJSON, input: ComponentJSON, request: UUID, pending: ComponentJSON) {
        guard binding.text("entry") == "carddav", !workspace.isPreview, let session = ChatSession(workspace),
              session.device != nil, session.lease != nil,
              let read = CardDAVRead(client: client, binding: binding, action: action, row: row,
                                     input: input, request: request, pending: pending) else { return nil }
        self.session = session
        self.read = read
    }

    @MainActor
    mutating func accept(_ response: ComponentJSON, approval: ComponentJSON?, workspace: Workspace) -> Bool {
        session == ChatSession(workspace) && read.accept(response, approval: approval)
    }

    @MainActor
    func current(_ client: ComponentClient, workspace: Workspace) -> Bool {
        session == ChatSession(workspace) && read.current(client)
    }
}

struct CardDAVHandoff: View {
    let workspace: Workspace
    let client: ComponentClient
    let offer: CardDAVOffer
    @ViewState private var expired = false

    var body: some View {
        let read = offer.read
        VStack(alignment: .leading, spacing: 8) {
            if expired || !offer.current(client, workspace: workspace) {
                Text(L10n.text("Access changed. Check the result and select the address again."))
                    .foregroundStyle(DesktopWarning())
            } else {
                if !read.source.permitsStorage {
                    Text(L10n.text("To save a draft, allow storage for this Nextcloud address book."))
                        .desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
                }
                if client.contactDestinations(from: read.source.page).isEmpty {
                    Text(L10n.text("In this Area, connect an Email view with local draft access or an Apple Calendar view with permission to add events."))
                        .desktopUIFont(.caption).foregroundStyle(ReviewSecondary())
                } else {
                    ForEach(read.addresses) { address in
                        if let selection = CardDAVSelection(read, address: address) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: address.caption).desktopContentFont()
                                ContactAddressHandoff(workspace: workspace, client: client, binding: read.source.page,
                                                      recipient: .card(selection))
                            }
                            .accessibilityElement(children: .contain)
                        }
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .privacySensitive()
        .task {
            guard let end = read.expires else { return }
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            expired = true
        }
    }
}

extension CardDAVAddress {
    var caption: String {
        "\(id). " + [label, value].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

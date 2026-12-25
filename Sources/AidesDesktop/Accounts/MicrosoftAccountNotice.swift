import AidesCore
import SwiftUI

/// Provider destinations are fixed in the client. Never follow a URL in a
/// package, account label, provider error or disconnect response.
enum MicrosoftGrant: String {
    case outlook, onedrive

    init?(_ row: AccountConnectionSummary) {
        guard row.method == "oauth", row.entry == row.declaration else { return nil }
        self.init(rawValue:row.entry)
    }

    init?(_ row: ComponentJSON) {
        guard row.text("method") == "oauth", row["entry"] == row["declaration"],
              row.text("origin") == ComponentOAuthService.onedrive.origin else { return nil }
        self.init(rawValue:row.text("entry"))
    }

    var title: String { self == .onedrive ? "OneDrive" : "Outlook" }

    static var notice: String {
        L10n.text("Disconnecting in Aides stops workspace access. Review Outlook and OneDrive permissions separately at Microsoft. Ask your administrator to revoke any access they granted.")
    }

    static var destinations: [(String,String)] {
        [(L10n.text("Personal Microsoft account"),"https://account.microsoft.com/privacy/app-access"),
         (L10n.text("Work or school account"),"https://myapps.microsoft.com/")]
    }
}

struct MicrosoftAccountNotice: View {
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(MicrosoftGrant.notice).fixedSize(horizontal:false,vertical:true)
            let links = MicrosoftGrant.destinations
            ForEach(links.indices,id:\.self) { index in
                if let url = URL(string:links[index].1) {
                    Link(links[index].0,destination:url).desktopLink()
                }
            }
        }.desktopUIFont(.callout)
    }
}

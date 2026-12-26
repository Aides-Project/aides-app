import AidesCore
import Foundation

/// A public component contract, never a cached MCP descriptor. The SDK owns
/// conformance/drive. Only copy may vary within each operation in v1.
enum GoogleDriveContract {
    static func reserves(_ value: String?) -> Bool {
        guard let value, let host = URLComponents(string:value)?.host?.lowercased()
            .trimmingCharacters(in:CharacterSet(charactersIn:".")) else { return false }
        return ["drive.googleapis.com","www.googleapis.com","drivemcp.googleapis.com"].contains(host)
    }

    static func reference(_ op: CJ) -> GoogleDrivePurpose? {
        let profile = op["execution"]?["profile"]?["id"]?.text ?? ""
        return GoogleDrivePurpose(rawValue:profile) ?? GoogleDrivePurpose(rawValue:op["connection"]?.text ?? "")
    }

    static func validate(_ body: CJ, entry: String, minimum: String) throws {
        let invalid = StorageError("Invalid Google Drive connector.")
        let operations = try body.entries("operations","connector")
        // These dedicated adapters share an authority with Drive. Keep the
        // network reservation intact, and separate human and agent clients.
        if ["googlecalendar","blogger","searchconsole","searchconsoleagent"].contains(entry) {
            guard try !PackageContract.precedes(minimum,"0.8.3"),
                  body["connections"] == .array([.object([
                      "id":.string(entry),"origin":.string("https://www.googleapis.com")
                  ])]), !operations.isEmpty else { throw invalid }
            for op in operations {
                guard op["connection"] == .string(entry), let execution = op["execution"],
                      execution["adapter"] == .string("host"), execution["url"] == nil,
                      execution["profile"]?["id"] == .string(entry),
                      let callers = op["availability"]?.strings, !callers.isEmpty,
                      callers.count == op["availability"]?.arrayValue?.count else { throw invalid }
                switch execution["capability"]?.stringValue {
                case "service":
                    if entry == "searchconsoleagent" {
                        guard callers == ["agent"], execution["action"] == .string("read") else { throw invalid }
                    } else {
                        guard Set(callers).isSubset(of:["view","widget"]) else { throw invalid }
                    }
                case "sync":
                    guard entry == "googlecalendar", callers == ["automation"],
                          execution["action"] == .string("refresh") else { throw invalid }
                default: throw invalid
                }
            }
            return
        }
        guard let purpose = GoogleDrivePurpose(rawValue:entry) else {
            guard !(body["connections"]?.list ?? []).contains(where:{
                GoogleDrivePurpose(rawValue:$0["id"]?.text ?? "") != nil || reserves($0["origin"]?.text)
            }), !operations.contains(where:{
                reference($0) != nil || reserves($0["execution"]?["url"]?.text)
            }) else { throw invalid }
            return
        }
        guard try !PackageContract.precedes(minimum,"0.8.1"),
              body.objectValue?.count == (purpose == .view ? 3 : 2),
              body["connections"] == .array([.object(["id":.string(entry),"origin":.string(purpose.origin)])]),
              purpose != .view || body["resources"] == .array([.object(["id":.string("folder"),"type":.string("directory")])]),
              operations.contains(where:{ $0["execution"]?["capability"] == .string("service") })
        else { throw invalid }
        for op in operations {
            let fields = op.objectValue?.filter { !["name","description","aliases"].contains($0.key) }
            guard let fields, let id = op["id"]?.stringValue, let pin = contracts[purpose]?[id],
                  try TaskBasis.fingerprint(fields) == pin else { throw invalid }
        }
    }

    /// OAuth consent is offered only to the separately reviewed catalog entry.
    /// The installer checks signatures and the gateway rechecks bytes at commit.
    static func trusted(_ package: InstalledComponent, installation: UUID) -> Bool {
        guard package.installation == installation, package.generation != nil,
              let origin = package.github, origin.official, origin.repositoryID == 1508706315,
              origin.repository == "Aides-Project/comp-google-drive", package.manifest.id == "google-drive",
              origin.version == package.manifest.version, origin.digest == package.digest,
              origin.digest == package.source else { return false }
        return true
    }

    // SHA-256 over sorted JSON of each operation without name, description or aliases.
    // GoogleDriveContractTests checks every entry against the SDK fixtures.
    private static let contracts: [GoogleDrivePurpose:[String:String]] = [
        .view: [
            "browse":"c5b063894ae22a8c9d63ca961a4a211c054b4b01525f88e92d07b59d61ebccf1",
            "details":"07c89f6d73ef2f6f2053a14215eecbdae56edfa9336c9e8c749e44001d07652d",
            "preview":"5e0a9bc4457749da47c25bd7f297dc6bf4d03e680dcfab144c4c9a180be2d8c9",
            "download":"65d65baa9ac016a36e626c0b835e3d3bdc8b131d712f505b52ca657e52c6e760",
            "export":"32cdaa0bc2f0d587448d541a61f5edc3e0c8d26b23a9cdbe838aff8ab96f3116",
            "upload":"83a567a4dc39d7c1ca66af73485c4e1fe52614eb495d982e18b6a511cf150c45",
            "list":"0c655ce5e946dce80ef0fd31d67003ef5cd311ef2fb4117a63730fa2906c6f0d",
            "read":"eeffb95fe5d53434fe7071342af71f777f3d8cc068824cd2b7a49f56c9c52068",
        ],
        .agent: [
            "find":"1c3ab641ca3212e64c5261406dcc5444c0b7ba151a9d4880768243ad414bde12",
            "details":"610d786e3800ac28051bbbab4777350e650415019233a3b07e6ceddba0928ec5",
            "extract":"cb44c4803cd55782c5e891b79873efe03d5b7eb95811877d161d1724a4980cc2",
        ],
    ]
}

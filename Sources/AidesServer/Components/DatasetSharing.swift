import AidesCore
import Foundation
import Vapor

/// A viewer can obtain scalar columns of one collection. Shares never become
/// installations, bindings, agent handles, account grants or dataset owners.
private struct DatasetShare {
    let id: UUID
    let source: UUID
    let target: UUID
    let dataset: UUID
    let collection: String
    let fields: [String]
    let expires: Int

    static func columns(_ collection: CJ) -> [String] {
        let properties = collection["schema"]?["properties"]?.objectValue ?? [:]
        return properties.compactMap { name, field -> String? in
            guard !["id","version"].contains(name), collection["references"]?[name] == nil,
                  ["boolean","integer","number","string"].contains(field["type"]?.text ?? ""),
                  field["format"] == nil || ["decimal","date","date-time"].contains(field["format"]?.text ?? "")
            else { return nil }
            return name
        }.sorted()
    }

    init(_ id:UUID, row:CJ, state:ServerState, now:Int) throws {
        guard row["purpose"] == .string("area-preview"),
              let source = row["area"]?.uuid, let target = row["target"]?.uuid, target != source,
              let device = row["grantor"]?.uuid, let dataset = row["dataset"]?.uuid,
              let current = state.components.datasets[dataset], current.area == source,
              let schema = row["schema"]?.stringValue, try TaskBasis.fingerprint(current.definition) == schema,
              let collection = row["collection"]?.stringValue,
              let descriptor = current.definition["collections"]?.list.first(where: { $0["id"] == .string(collection) }),
              let names = row["fields"]?.strings, names.count == row["fields"]?.list.count, (1...16).contains(names.count),
              Set(names).count == names.count, Set(names).isSubset(of:Self.columns(descriptor)),
              let expires = row["expires"]?.intValue, expires > now else { throw Abort(.forbidden) }
        // An absent grantor invalidates this share, not the viewer's session.
        guard state.app.devices.contains(where: { $0.id == device }) else { throw Abort(.forbidden) }
        try state.requireArea(source)
        try state.requireArea(target)
        self.id = id
        self.source = source
        self.target = target
        self.dataset = dataset
        self.collection = collection
        self.fields = names.sorted()
        self.expires = expires
    }

    func summary(outgoing:Bool) -> CJ {
        var summary = ["id":CJ.id(id),"fields":.array(fields.map(CJ.string)), "expires":.int(expires)]
        if outgoing {
            summary["dataset"] = .id(dataset)
            summary["collection"] = .string(collection)
            summary["target"] = .id(target)
        } else {
            summary["source"] = .id(source)
        }
        return .object(summary)
    }

    func project(_ set:ComponentDataset, offset:Int) throws -> CJ {
        let rows = set.records[collection] ?? []
        guard (0...rows.count).contains(offset) else { throw Abort(.badRequest) }
        var payload = [CJ]()
        var size = 0
        for record in rows.dropFirst(offset).prefix(50) {
            try Task.checkCancellation()
            var values = [String:CJ]()
            for key in fields {
                guard let value = record[key] else { continue }
                switch value {
                case .array,.object: throw Abort(.forbidden)
                default: values[key] = value
                }
            }
            size += try JSONEncoder().encode(values).count
            if size > 256 << 10 {
                guard !payload.isEmpty else { throw Abort(.payloadTooLarge) }
                break
            }
            payload.append(.object(values))
        }
        let next = offset + payload.count
        guard Double(expires) > Date.now.timeIntervalSince1970 else { throw Abort(.forbidden) }
        return .object(["items":.array(payload), "expires":.int(expires),
                        "next":next < rows.count ? .int(next) : .null])
    }
}

extension OperationGateway {
    func manageShares(_ p:CJ, device:UUID, service:AidesService) async throws -> CJ {
        let area = try p.identifier("area")
        let action = try p.field("action")
        guard p["project"] == nil else { throw Abort(.forbidden) }
        @Sendable func checkIdentity(_ state: ServerState) throws {
            if p["workspaceID"] != nil, p["workspaceID"]?.uuid != state.workspaceID { throw Abort(.conflict) }
        }
        if action == "shares" {
            try p.fields("action workspaceID area share offset","shares")
            return try await service.store.inspect { state,_ in
                var subject = try policy.page(device,in:state)
                try checkIdentity(state)
                try state.requireArea(area)
                subject.area = area
                let now = Int(Date.now.timeIntervalSince1970)
                let rows = state.components.shares ?? [:]
                if p["share"] != nil {
                    let id = try p.identifier("share")
                    guard let row = rows[id] else { throw Abort(.forbidden) }
                    let grant = try DatasetShare(id,row:row,state:state,now:now)
                    guard grant.target == area, let set = state.components.datasets[grant.dataset] else { throw Abort(.forbidden) }
                    guard let offset = (p["offset"] ?? .int(0)).intValue else { throw Abort(.badRequest) }
                    return try observed("share_projection",scope:subject,target:id,key:String(offset)) {
                        try grant.project(set,offset:offset)
                    }
                }
                guard p["offset"] == nil else { throw Abort(.badRequest) }
                var available = [CJ](), outgoing = [CJ](), incoming = [CJ]()
                for dataset in state.components.datasets.values where dataset.area == area {
                    for item in dataset.definition["collections"]?.list ?? [] {
                        let names = DatasetShare.columns(item)
                        guard !names.isEmpty, let collection = item["id"] else { continue }
                        available.append(.object(["dataset":.id(dataset.id),"collection":collection,
                                                  "fields":.array(names.map(CJ.string))]))
                    }
                }
                for (id,row) in rows.sorted(by:{ $0.key.uuidString < $1.key.uuidString }) {
                    guard let grant = try? DatasetShare(id,row:row,state:state,now:now) else { continue }
                    if grant.source == area { outgoing.append(grant.summary(outgoing:true)) }
                    if grant.target == area { incoming.append(grant.summary(outgoing:false)) }
                }
                return .object(["available":.array(available),"outgoing":.array(outgoing),"incoming":.array(incoming),
                                "revision":.int(state.contextRevision ?? 0)])
            }
        }

        guard let revision = p["revision"]?.intValue else { throw Abort(.badRequest) }
        return try await service.store.update { state in
            _ = try policy.page(device,in:state)
            try checkIdentity(state)
            try state.requireArea(area)
            try state.editContext(revision,device:device)
            var rows = state.components.shares ?? [:]
            if action == "unshare" {
                try p.fields("action workspaceID area share revision","unshare")
                let id = try p.identifier("share")
                guard rows[id]?["area"]?.uuid == area else { throw Abort(.forbidden) }
                rows[id] = nil
                state.components.shares = rows.isEmpty ? nil : rows
                return .object([:])
            }
            try p.fields("action workspaceID area target dataset collection fields duration revision","share")
            guard action == "share", let seconds = p["duration"]?.intValue, (1...604800).contains(seconds),
                  let dataset = p["dataset"]?.uuid, let source = state.components.datasets[dataset], source.area == area
            else { throw Abort(.forbidden) }
            let now = Int(Date.now.timeIntervalSince1970)
            let id = UUID()
            let row = CJ.object(["area":.id(area),"target":p["target"] ?? .null,"dataset":.id(dataset),
                "fields":p["fields"] ?? .null,"collection":p["collection"] ?? .null,"grantor":.id(device),
                "purpose":.string("area-preview"),"schema":.string(try TaskBasis.fingerprint(source.definition)),
                "expires":.int(now + seconds)])
            let grant = try DatasetShare(id,row:row,state:state,now:now)
            rows = rows.filter { ($0.value["expires"]?.intValue ?? 0) > now }
            guard rows.count < 256 else { throw Abort(.badRequest) }
            rows[id] = row
            state.components.shares = rows
            return grant.summary(outgoing:true)
        }
    }
}

extension ServerState {
    mutating func revokeDatasetShares(for device: UUID) {
        guard let shares = components.shares else { return }
        let retained = shares.filter { $0.value["grantor"]?.uuid != device }
        guard retained.count != shares.count else { return }
        components.shares = retained.isEmpty ? nil : retained
        contextRevision = (contextRevision ?? 0) + 1
    }
}

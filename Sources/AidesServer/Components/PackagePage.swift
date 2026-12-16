import Foundation
import AidesCore

extension PackageContract {
    func validatePage(_ body: CJ, path:String) throws {
        try body.fields("title layout dataSources state actions navigation configuration emptyState errorState accessibility size refresh target",path)
        try body.packageString("title",path)
        guard let layout = body["layout"]?.arrayValue, !layout.isEmpty else { throw StorageError("layout: \(path)/layout") }
        let sources = try body.entries("dataSources",path)
        let actions = try body.entries("actions",path)
        guard sources.count <= 24, actions.count <= 24 else { throw StorageError("layout: " + path) }
        for ref in sources + actions {
            let at = path + "/" + (try ref.field("id"))
            try ref.fields("id operation input name",at)
            if let input = ref["input"], input.objectValue == nil { throw StorageError("object: \(at)/input") }
            try ref.packageString("operation",at)
        }
        var count = 0
        func visit(_ nodes:[CJ], depth:Int) throws {
            guard depth <= 8 else { throw StorageError("layout: " + path) }
            for node in nodes {
                count += 1
                guard count <= 200, (node["fields"]?.list.count ?? 0) <= 24 else { throw StorageError("layout: " + path) }
                try node.fields("type id title text source fields children action options asset target visibleWhen accessibility","layout")
                guard ["stack","row","group","text","icon","image","markdown","list","table","stat","form","input","toggle","picker","chart","calendar","code","diff","button","navigation"].contains(node["type"]?.text ?? "") else { throw StorageError("layout: type") }
                if let asset = node["asset"], !asset.text.hasPrefix("assets/") || files[asset.text] == nil {
                    throw StorageError("missing: layout/asset")
                }
                if let ref = node["source"], !sources.contains(where: { $0["id"] == ref }) { throw StorageError("dependency: layout/source") }
                if let ref = node["action"], !actions.contains(where: { $0["id"] == ref }) { throw StorageError("dependency: layout/action") }
                if let children = node["children"] {
                    guard let array = children.arrayValue else { throw StorageError("layout: " + path) }
                    try visit(array, depth:depth+1)
                }
            }
        }
        try visit(layout,depth:0)
    }
}

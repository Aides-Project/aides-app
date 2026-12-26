import AidesCore
import Foundation

extension WorkspaceOffice {
    static func isExport(_ op: CJ, binding: ComponentBinding) -> Bool {
        guard GoogleOfficeFile(rawValue:binding.entry)?.agent == false,
              let execution = op["execution"] else { return false }
        return op["id"] == .string("export") && op["connection"] == .string(binding.entry) &&
            op["availability"] == .array([.string("view")]) && op["resources"] == .array([.string("service")]) &&
            execution["profile"]?["id"] == .string(binding.entry) && execution["adapter"] == .string("host") &&
            execution["capability"] == .string("service") && execution["action"] == .string("create")
    }

    /// A local list can mint an opaque directory handle only. It is never
    /// an OAuth operation and cannot enumerate files, even after rebinding.
    static func isOutputList(_ op: CJ) -> Bool {
        op["id"] == .string("list") && op["connection"] == nil &&
        op["resources"] == .array([.string("service")]) && op["effects"] == .array([.string("read")]) &&
        op["availability"] == .array([.string("view")]) &&
        op["execution"] == .object(["adapter":.string("host"),"version":.int(1),
                                   "capability":.string("file"),"action":.string("list")])
    }

    static func verifyOutput(_ settings: CJ, binding: ComponentBinding, target: UUID?) throws {
        let grants = try HostFileSelection.grants(settings)
        let ops = Set(settings["operations"]?.strings ?? [])
        if grants.isEmpty && ops.isDisjoint(with:["list","export"]) { return }
        guard GoogleOfficeFile(rawValue:binding.entry)?.agent == false,
              ops.isSuperset(of:["list","export"]), let target, grants.count == 1,
              let grant = grants["output"], grant.target == target, grant.binding == binding.id,
              grant.actions == ["create"], grant.pin.name == nil, grant.metric == nil,
              grant.installation == binding.component, grant.area == binding.area, grant.entry == binding.entry,
              GoogleOfficeFile.valid(grant.resource), settings["resources"] == .array([.string(grant.resource)]),
              settings["slots"] == nil, settings["directoryID"] == nil, settings["dataset"] == nil
        else { throw ComponentAdapterError.denied }
    }
}

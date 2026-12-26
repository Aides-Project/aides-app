import Foundation

/// Use the same SemVer ordering for unsigned previews and verified archives.
package enum ComponentVersion {
    package static func version(_ s: String) throws -> [Int] {
        guard s.wholeMatch(of: /(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?/) != nil else { throw StorageError("version") }
        let base = s.prefix { $0 != "+" }
        if let dash = base.firstIndex(of:"-") {
            for identifier in base[base.index(after:dash)...].split(separator:".") {
                if identifier.count > 1, identifier.first == "0", identifier.allSatisfy(\.isNumber) {
                    throw StorageError("version")
                }
            }
        }
        let numbers = s.prefix { $0 != "-" && $0 != "+" }.split(separator:".").compactMap { Int($0) }
        guard numbers.count == 3 else { throw StorageError("version") }
        return numbers
    }

    package static func supports(_ minimum: String, host: String = HostCapability.componentVersion) throws -> Bool {
        try !precedes(host, minimum)
    }

    /// Build metadata is not part of precedence. Compare numeric prerelease
    /// identifiers by length before ASCII order so large identifiers cannot overflow.
    package static func precedes(_ current:String, _ proposed:String) throws -> Bool {
        let left = try version(current)
        let right = try version(proposed)
        if left != right { return left.lexicographicallyPrecedes(right) }
        func identifiers(_ value:String) -> [Substring] {
            let core = value.prefix { $0 != "+" }
            guard let dash = core.firstIndex(of:"-") else { return [] }
            return core[core.index(after:dash)...].split(separator:".")
        }
        let a = identifiers(current), b = identifiers(proposed)
        if a.isEmpty || b.isEmpty { return !a.isEmpty && b.isEmpty }
        for (x,y) in zip(a,b) where x != y {
            let nx = x.allSatisfy(\.isNumber), ny = y.allSatisfy(\.isNumber)
            if nx != ny { return nx }
            if nx, x.utf8.count != y.utf8.count { return x.utf8.count < y.utf8.count }
            return x.utf8.lexicographicallyPrecedes(y.utf8)
        }
        return a.count < b.count
    }
}

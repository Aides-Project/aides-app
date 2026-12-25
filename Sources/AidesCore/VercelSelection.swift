import Foundation

/// A binding grants one immutable team/project pair and optionally one exact
/// domain. The domain is a path segment for Vercel, never a network target.
package struct VercelSelection: Equatable, Sendable {
    package let team: String
    package let project: String
    package let domain: String?

    package init?(_ resource: String) {
        guard resource.utf8.count <= 456 else { return nil }
        let parts = resource.components(separatedBy:"/")
        guard (2...3).contains(parts.count),
              parts[0].wholeMatch(of:/team_[A-Za-z0-9]{1,96}/) != nil,
              parts[1].wholeMatch(of:/prj_[A-Za-z0-9]{1,96}/) != nil else { return nil }
        team = parts[0]
        project = parts[1]
        if parts.count == 3 {
            let labels = parts[2].components(separatedBy:".")
            guard parts[2].utf8.count <= 253, labels.count >= 2,
                  let last = labels.last, last.contains(where: { $0.isLetter }),
                  labels.allSatisfy({ $0.wholeMatch(of:/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/) != nil })
            else { return nil }
            domain = parts[2]
        } else {
            domain = nil
        }
    }
}

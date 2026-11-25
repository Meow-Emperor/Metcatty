// Metcatty — GPL-3.0-or-later.
// Group tree derived from host `group` paths (ported from Netcatty's
// GroupNode building in domain/).
import Foundation

public struct GroupNode: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var children: [GroupNode]
    public var hostCount: Int

    /// `nil` children make SwiftUI `OutlineGroup` treat the node as a leaf.
    public var optionalChildren: [GroupNode]? { children.isEmpty ? nil : children }
}

public enum GroupTree {
    public static func normalize(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }

    /// Builds a sorted tree from host groups plus explicitly created groups.
    public static func build(hosts: [Host], customGroups: [String]) -> [GroupNode] {
        final class MutableNode {
            var name: String
            var path: String
            var children: [String: MutableNode] = [:]
            var directHosts = 0
            init(name: String, path: String) { self.name = name; self.path = path }
            func freeze() -> GroupNode {
                let kids = children.values.map { $0.freeze() }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return GroupNode(name: name, path: path, children: kids,
                                 hostCount: directHosts + kids.reduce(0) { $0 + $1.hostCount })
            }
        }
        let root = MutableNode(name: "", path: "")
        func node(for path: String) -> MutableNode {
            var cur = root
            var acc: [String] = []
            for part in path.split(separator: "/") {
                acc.append(String(part))
                let key = String(part)
                if let next = cur.children[key] { cur = next } else {
                    let n = MutableNode(name: key, path: acc.joined(separator: "/"))
                    cur.children[key] = n
                    cur = n
                }
            }
            return cur
        }
        for g in customGroups {
            let p = normalize(g)
            if !p.isEmpty { _ = node(for: p) }
        }
        for h in hosts {
            guard let g = h.group else { continue }
            let p = normalize(g)
            if !p.isEmpty { node(for: p).directHosts += 1 }
        }
        return root.freeze().children
    }

    /// True if `hostGroup` equals `path` or is nested under it.
    public static func contains(path: String, hostGroup: String?) -> Bool {
        guard let hostGroup else { return false }
        let h = normalize(hostGroup)
        return h == path || h.hasPrefix(path + "/")
    }
}

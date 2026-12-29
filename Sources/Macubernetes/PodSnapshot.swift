import Foundation

/// Immutable publication unit for one successful LIST or coalesced watch event.
/// Sorting, lookup construction and history generation happen on the subscription task.
final class PodSnapshot: Sendable {
    let rows: [Pod]
    let index: [String: Int]
    let namespaces: [String]
    let byNamespace: [String: Int]
    let byNode: [String: Int]
    let runningCount: Int
    let runningByNamespace: [String: Int]
    let healthCounts: [PodHealth: Int]
    let healthByNamespace: [String: [PodHealth: Int]]
    private let healthByRow: [PodHealth]
    let terms: [String]
    private let attention: IndexSet
    let changes: [String]
    static let empty = PodSnapshot([], previous: nil)

    init(_ source: [Pod], previous: PodSnapshot?) {
        var rows = source
        rows.sort { a, b in a.name == b.name ? a.namespace < b.namespace : a.name < b.name }
        var terms = [String]()
        var attention = IndexSet()
        var healthCounts = [PodHealth: Int]()
        var healthByNamespace = [String: [PodHealth: Int]]()
        var healthByRow = [PodHealth]()
        healthByRow.reserveCapacity(rows.count)
        var index = [String: Int]()
        var spaces = [String: Int]()
        var nodes = [String: Int]()
        var running = 0
        var runningSpaces = [String: Int]()
        terms.reserveCapacity(rows.count)
        index.reserveCapacity(rows.count)
        var updates = [String]()
        for (i, p) in rows.enumerated() {
            index[p.uid] = i
            if !p.namespace.isEmpty { spaces[p.namespace, default: 0] += 1 }
            if !p.node.isEmpty { nodes[p.node, default: 0] += 1 }
            // Overview counts the Kubernetes phase, independently of the displayed reason.
            if (p.rawPhase ?? p.phase) == "Running" {
                running += 1
                if !p.namespace.isEmpty { runningSpaces[p.namespace, default: 0] += 1 }
            }
            let health: PodHealth
            if let old = previous, let pos = old.index[p.uid], old.rows[pos] == p {
                terms.append(old.terms[pos])
                health = old.healthByRow[pos]
            } else {
                let status = p.statusText
                health = PodHealth(status)
                var fields = [p.name, p.ip, p.phase, p.namespace, p.node]
                if let phase = p.rawPhase { fields.append(phase) }
                if status != p.phase { fields.append(status) }
                terms.append(fields.joined(separator: "\u{0}").lowercased())
            }
            healthByRow.append(health)
            healthCounts[health, default: 0] += 1
            healthByNamespace[p.namespace, default: [:]][health, default: 0] += 1
            if health.needsAttention { attention.insert(i) }
        }
        // Bound the strings created for very large relists, even on wholesale replacements.
        if let old = previous {
            for row in old.rows.reversed() where index[row.uid] == nil {
                updates.append("− \(row.name)")
                if updates.count == 80 { break }
            }
            if updates.count < 80 {
                for p in rows.reversed() {
                    if let pos = old.index[p.uid] {
                        if p == old.rows[pos] { continue }
                        updates.append("~ \(p.name)   \(p.statusText)   \(p.ready)   ↻ \(p.restarts)")
                    } else {
                        updates.append("+ \(p.namespace)/\(p.name)   \(p.statusText)")
                    }
                    if updates.count == 80 { break }
                }
            }
        }
        self.rows = rows
        self.index = index
        self.terms = terms
        self.attention = attention
        self.healthCounts = healthCounts
        self.healthByNamespace = healthByNamespace
        self.healthByRow = healthByRow
        self.byNamespace = spaces
        self.byNode = nodes
        self.runningCount = running
        self.runningByNamespace = runningSpaces
        self.namespaces = spaces.keys.sorted()
        self.changes = updates.reversed()
    }

    func filter(namespaces: Set<String>, node: String, query: String, attentionOnly: Bool = false)
        -> (rows: [Pod], attentionCount: Int)
    {
        if namespaces.isEmpty && node.isEmpty && query.isEmpty {
            return (attentionOnly ? attention.map { rows[$0] } : rows, attention.count)
        }
        let term = query.lowercased()
        var result = [Pod]()
        var count = 0
        for (i, p) in rows.enumerated() {
            if !namespaces.isEmpty && !namespaces.contains(p.namespace) { continue }
            if !node.isEmpty && p.node != node { continue }
            if !term.isEmpty && !terms[i].contains(term) { continue }
            let flagged = attention.contains(i)
            if flagged { count += 1 }
            if flagged || !attentionOnly { result.append(p) }
        }
        return (result, count)
    }
}

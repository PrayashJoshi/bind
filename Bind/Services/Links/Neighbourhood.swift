import Foundation

/// A file one link away from a centre, or a link that leads nowhere.
nonisolated struct Neighbour: Sendable, Hashable, Identifiable {
    enum Target: Sendable, Hashable {
        case file(UUID)
        case missing(key: String)
        case ambiguous(key: String)

        var sourceID: UUID? {
            if case .file(let id) = self { id } else { nil }
        }
    }

    let target: Target
    let name: String
    var kind: DocumentKind?
    var lastOpenedAt: Date?
    var links = 0
    var isEmbed = false
    /// It links to the centre and the centre links back. One card, in "Linked from".
    var isTwoWay = false

    var id: Target { target }

    var sourceID: UUID? { target.sourceID }

    /// Recently opened first, then by how often it's linked, then by name.
    static func ranked(_ first: Neighbour, before second: Neighbour) -> Bool {
        switch (first.lastOpenedAt, second.lastOpenedAt) {
        case (let a?, let b?) where a != b: return a > b
        case (_?, nil): return true
        case (nil, _?): return false
        default: break
        }
        if first.links != second.links { return first.links > second.links }
        return first.name.localizedStandardCompare(second.name) == .orderedAscending
    }
}

/// What one file is directly connected to, ranked.
nonisolated struct Neighbourhood: Sendable, Hashable {
    /// Which way a connection runs, and so which side of the centre it sits on.
    enum Side: Sendable, Hashable {
        case linkedFrom, linksTo
    }

    var linkedFrom: [Neighbour] = []
    var linksTo: [Neighbour] = []

    var isEmpty: Bool { linkedFrom.isEmpty && linksTo.isEmpty }

    func neighbours(on side: Side) -> [Neighbour] { side == .linkedFrom ? linkedFrom : linksTo }

    func place(of id: Neighbour.ID) -> (side: Side, index: Int)? {
        if let index = linksTo.firstIndex(where: { $0.target == id }) { return (.linksTo, index) }
        return linkedFrom.firstIndex { $0.target == id }.map { (.linkedFrom, $0) }
    }
}

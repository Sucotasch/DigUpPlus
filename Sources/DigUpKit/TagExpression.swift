import Foundation

/// The operator a tag term applies to the set built so far. The first term's operator applies to everything in the
/// scope: `not` starts from "everything except this tag", while `and` (and `or`, which has nothing to add to at the
/// start) starts from the tag's own files.
public enum TagOp: String, Sendable, CaseIterable {
    case and
    case or
    case not
}

/// One tag in an expression: the exact name (as typed or picked) and its operator. Duplicates are allowed on purpose:
/// `#a -#a` selects nothing, `#a +#a` is `#a`.
public struct TagTerm: Equatable, Sendable {
    public let name: String
    public let op: TagOp

    public init(name: String, op: TagOp = .and) {
        self.name = name
        self.op = op
    }
}

/// Evaluates a tag expression strictly left to right: `S = first` (a leading `not` starts from `universe \ first`),
/// then every next term intersects (`and`), unions (`or`) or subtracts (`not`) in order. The sets come from a resolver
/// (the store's `taggedIDs`), so the algebra itself stays free of SQL and testable.
public enum TagExpression {
    public static func evaluate(_ terms: [TagTerm], resolve: (String) throws -> Set<Int64>,
                                universe: Set<Int64>) rethrows -> Set<Int64> {
        guard let first = terms.first else { return [] }
        var current = try resolve(first.name)
        if first.op == .not {
            current = universe.subtracting(current)
        } else {
            current.formIntersection(universe)
        }
        for term in terms.dropFirst() {
            let set = try resolve(term.name)
            switch term.op {
            case .and: current.formIntersection(set)
            case .or: current.formUnion(set.intersection(universe))
            case .not: current.subtract(set)
            }
        }
        return current
    }
}

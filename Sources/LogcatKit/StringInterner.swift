/// Shares one copy of each repeated string. Tags repeat millions of times, and each one longer than the 15 bytes
/// Swift stores inline is otherwise its own heap allocation.
public struct StringInterner: Sendable {
    private var pool: Set<String> = []
    private let limit: Int

    /// Stops adding strings after `limit`, so a stream of unique values can't grow the pool without bound.
    public init(limit: Int = 10_000) {
        self.limit = limit
    }

    public var count: Int { pool.count }

    public mutating func intern(_ string: String) -> String {
        guard string.utf8.count > 15 else { return string }
        // String equality ignores Unicode normalization; a tag keeps its own bytes unless they match exactly.
        if let existing = pool.firstIndex(of: string) {
            return pool[existing].utf8.elementsEqual(string.utf8) ? pool[existing] : string
        }
        guard pool.count < limit else { return string }
        pool.insert(string)
        return string
    }
}

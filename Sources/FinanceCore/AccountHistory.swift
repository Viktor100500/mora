import Foundation

public extension Transaction {
    /// Use the credited amount, including any currency conversion, on the receiving account.
    func amount(on accountID: UUID) -> Decimal? {
        if self.accountID == accountID { return amount }
        guard kind == .transfer, destinationAccountID == accountID else { return nil }
        return destinationAmount
    }
}

/// Index one ledger snapshot once. Scrolling and changing categories only slice
/// the ordered indices, even when the selected category spans many years.
public struct AccountHistory: Sendable {
    public enum Filter: Hashable, Sendable {
        case category(UUID)
        case uncategorized(TransactionKind)
        case incomingTransfer
        case outgoingTransfer
    }

    public struct Group: Identifiable, Sendable {
        public let id: Filter
        public let category: Category?
        public let total: Decimal
        public let count: Int

        public var fallbackTitle: String {
            switch id {
            case .incomingTransfer: "Входящие переводы"
            case .outgoingTransfer: "Исходящие переводы"
            case .uncategorized(.income): "Без категории · доход"
            default: "Без категории"
            }
        }

        public var icon: String {
            switch id {
            case .incomingTransfer: "arrow.down.left"
            case .outgoingTransfer: "arrow.up.right"
            default: category?.icon ?? "tag"
            }
        }
    }

    private static let pageSize = 50
    private let accountID: UUID
    private let transactions: [Transaction]
    private let ordered: [Int]
    private let byFilter: [Filter: [Int]]
    public let groups: [Group]
    public private(set) var selection: Filter?
    private var limit = pageSize

    public init(accountID: UUID, ledger: Ledger) {
        self.accountID = accountID
        let rows = ledger.transactions
        transactions = rows
        let indices = rows.indices.filter { rows[$0].amount(on: accountID) != nil }
            .sorted { rows[$0].date > rows[$1].date }
        ordered = indices
        var totals: [Filter: Decimal] = [:]
        var buckets: [Filter: [Int]] = [:]
        var keys: [Filter] = []
        for index in indices {
            let row = rows[index]
            guard let amount = row.amount(on: accountID) else { continue }
            let key: Filter
            if row.kind == .transfer {
                key = amount > 0 ? .incomingTransfer : .outgoingTransfer
            } else {
                key = row.categoryID.map(Filter.category) ?? .uncategorized(row.kind)
            }
            if buckets[key] == nil { keys.append(key) }
            buckets[key, default: []].append(index)
            totals[key, default: 0] += amount
        }
        byFilter = buckets
        groups = keys.map { key in
            let category: Category?
            if case .category(let id) = key { category = ledger.category(id) } else { category = nil }
            return Group(id: key, category: category, total: totals[key, default: 0], count: buckets[key]?.count ?? 0)
        }.sorted { abs($0.total) > abs($1.total) }
    }

    private var matches: [Int] { selection.flatMap { byFilter[$0] } ?? ordered }
    public var count: Int { matches.count }
    public var visibleRows: some RandomAccessCollection<Transaction> {
        matches.prefix(limit).lazy.map { [transactions] in transactions[$0] }
    }

    public mutating func select(_ filter: Filter?) {
        selection = filter.flatMap { byFilter[$0] == nil ? nil : $0 }
        limit = Self.pageSize
    }

    public mutating func loadMore(after id: UUID) {
        guard limit < count, visibleRows.last?.id == id else { return }
        limit += Self.pageSize
    }

    public mutating func preservePosition(from previous: Self?) {
        guard let previous, previous.accountID == accountID else { return }
        select(previous.selection)
        if selection == previous.selection { limit = previous.limit }
    }
}

import XCTest
@testable import FinanceCore

final class AccountHistoryTests: XCTestCase {
    func testAllDatesPagingAndCategoryFilter() {
        let account = Account(name: "Old", archived: true), other = Account(name: "Other")
        let food = Category(name: "Food")
        var ledger = Ledger()
        ledger.accounts = [account, other]
        ledger.categories = [food]
        for i in 0..<503 {
            ledger.transactions.append(Transaction(date: Date(timeIntervalSince1970: Double(i) * 4_000_000),
                merchant: "Shop", amount: -2, accountID: account.id, categoryID: i % 2 == 0 ? food.id : nil))
        }
        ledger.transactions.append(Transaction(date: Date(), merchant: "Other", amount: -99, accountID: other.id, categoryID: food.id))
        var history = AccountHistory(accountID: account.id, ledger: ledger)
        XCTAssertEqual(history.count, 503)
        XCTAssertEqual(history.visibleRows.count, 50)
        XCTAssertEqual(history.groups.first?.total, -504)
        let last = history.visibleRows.last!.id
        history.loadMore(after: last)
        history.loadMore(after: last)
        XCTAssertEqual(history.visibleRows.count, 100)
        history.select(.category(food.id))
        XCTAssertEqual(history.visibleRows.count, 50)
        XCTAssertEqual(history.count, 252)
        for _ in 0..<6 { history.loadMore(after: history.visibleRows.last!.id) }
        XCTAssertEqual(Array(history.visibleRows), ledger.transactions.reversed().filter { $0.accountID == account.id && $0.categoryID == food.id })
        var refreshed = AccountHistory(accountID: account.id, ledger: ledger)
        refreshed.preservePosition(from: history)
        XCTAssertEqual(refreshed.visibleRows.count, 252)
        refreshed.select(nil)
        XCTAssertEqual(refreshed.count, 503)
        XCTAssertEqual(refreshed.visibleRows.count, 50)
        ledger.transactions.removeAll { $0.categoryID == food.id }
        var changed = AccountHistory(accountID: account.id, ledger: ledger)
        changed.preservePosition(from: history)
        XCTAssertNil(changed.selection)
        XCTAssertEqual(changed.count, 251)
    }

    func testTransfersUseLocalCurrencyAndKeepOriginalForEditing() throws {
        let a = Account(name: "A", currency: "USD"), b = Account(name: "B", currency: "EUR")
        var ledger = Ledger()
        ledger.accounts = [a, b]
        let now = Date()
        let transfer = Transaction(date: now, merchant: "FX", amount: -100, accountID: a.id,
                                   kind: .transfer, destinationAccountID: b.id, destinationAmount: 92)
        ledger.transactions = [transfer,
            Transaction(date: now, merchant: "Pay", amount: 124, accountID: b.id, kind: .income),
            Transaction(date: now, merchant: "Shop", amount: -7, accountID: b.id)]
        let source = AccountHistory(accountID: a.id, ledger: ledger)
        XCTAssertEqual(source.groups.first?.id, .outgoingTransfer)
        XCTAssertEqual(source.groups.first?.total, -100)
        var destination = AccountHistory(accountID: b.id, ledger: ledger)
        XCTAssertEqual(Array(destination.visibleRows), ledger.transactions)
        XCTAssertEqual(destination.groups.map(\.total), [124, 92, -7])
        destination.select(.incomingTransfer)
        XCTAssertEqual(Array(destination.visibleRows), [transfer])
        destination.select(.uncategorized(.expense))
        XCTAssertEqual(destination.visibleRows.first?.merchant, "Shop")
        try ledger.setAccountArchived(a.id, archived: true)
        try ledger.deleteArchivedAccount(a.id)
        let remaining = AccountHistory(accountID: b.id, ledger: ledger)
        XCTAssertEqual(remaining.groups.first { $0.id == .incomingTransfer }?.total, 92)
        XCTAssertEqual(AccountHistory(accountID: a.id, ledger: ledger).count, 0)
    }
}

import XCTest
import os
@testable import FinanceCore

final class BalanceReconciliationTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("ledger.json") }
    private var automation: MoraAutomation { MoraAutomation(fileURL: file) }
    private let date = Dates.parse("2026-11-30")!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MoraReconciliation-\(UUID())")
        _ = try automation.run("create_account", arguments: ["name": "Account", "currency": "USD", "opening_balance": "100", "kind": "checking"])
        _ = try LedgerFile.mutate(at: file) { $0.preferences.baseCurrency = "USD"; $0.preferences.rates = ["USD": 1] }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func read() throws -> Ledger { try LedgerFile.decode(Data(contentsOf: file)) }
    private func args(_ overrides: [String: Any] = [:]) -> [String: Any] {
        var values: [String: Any] = ["request_id": "reconcile", "account": "Account", "currency": "USD", "date": "2026-11-30", "expected_balance": "100", "target_balance": "80", "type": "expense", "category": "Продукты", "note": "User-confirmed missing groceries"]
        values.merge(overrides) { _, new in new }; return values
    }
    private func reconcile(_ overrides: [String: Any] = [:]) throws -> [String: Any] {
        try automation.run("reconcile_balance", arguments: args(overrides))
    }
    func testPreviewAndWritePreserveOpeningBalanceAndDatedHistory() throws {
        let before = try Data(contentsOf: file)
        let preview = try reconcile()
        XCTAssertEqual(preview["saved"] as? Bool, false)
        XCTAssertEqual(preview["adjustment"] as? String, "-20")
        XCTAssertEqual(preview["balance_after"] as? String, "80")
        XCTAssertEqual(try Data(contentsOf: file), before)
        let result = try reconcile(["dry_run": false])
        XCTAssertEqual(result["saved"] as? Bool, true)
        XCTAssertEqual(result["imported"] as? Int, 1)
        let ledger = try read(), account = try XCTUnwrap(read().accounts.first)
        XCTAssertEqual(account.openingBalance, 100)
        XCTAssertEqual(ledger.balance(account, through: Dates.parse("2026-11-29")!), 100)
        XCTAssertEqual(ledger.balance(account, through: date), 80)
        XCTAssertEqual(ledger.transactions.count, 1)
        XCTAssertTrue(ledger.transactions[0].isBalanceReconciliation)
        XCTAssertTrue(ledger.transactions[0].note.contains("100 USD → 80 USD"))
        XCTAssertEqual(ledger.importHistory.count, 1)
        XCTAssertEqual(ledger.importHistory[0].source, "MCP")
        let summary = ledger.summary(in: date)
        XCTAssertEqual(summary.expense, 20)
    }
    func testRetryAfterAnotherTransactionAndChangedPayloadProtection() throws {
        _ = try reconcile(["dry_run": false])
        _ = try LedgerFile.mutate(at: file) { ledger in
            ledger.transactions.append(Transaction(date: date, merchant: "Later purchase", amount: -5, accountID: ledger.accounts[0].id))
        }
        let before = try Data(contentsOf: file)
        let repeated = try reconcile(["dry_run": false])
        XCTAssertEqual(repeated["duplicates"] as? Int, 1)
        XCTAssertEqual(repeated["imported"] as? Int, 0)
        XCTAssertEqual(repeated["balance_after"] as? String, "75")
        XCTAssertEqual(try read().transactions.count, 2)
        for changed: [String: Any] in [["target_balance": "70"], ["note": "Different explanation"], ["date": "2026-11-29"]] {
            XCTAssertThrowsError(try reconcile(changed.merging(["dry_run": false]) { _, new in new }))
        }
        // A retry must not modify history or create an import.
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
    func testHistoricalContextIncludesBothTransferLegsAndIgnoresLaterTransactions() throws {
        _ = try LedgerFile.mutate(at: file) { ledger in
            let other = Account(name: "Other", currency: "USD", openingBalance: 50)
            ledger.accounts.append(other)
            ledger.transactions.append(Transaction(date: date, merchant: "Transfer", amount: -10, accountID: other.id, kind: .transfer, destinationAccountID: ledger.accounts[0].id, destinationAmount: 10))
            ledger.transactions.append(Transaction(date: Dates.parse("2026-12-01")!, merchant: "Next day", amount: -30, accountID: ledger.accounts[0].id))
        }
        let context = try automation.run("context", arguments: ["as_of_date": "2026-11-30"])
        let accounts = try XCTUnwrap(context["accounts"] as? [[String: Any]])
        XCTAssertEqual(context["balance_date"] as? String, "2026-11-30")
        XCTAssertEqual(accounts[0]["balance"] as? String, "110")
        XCTAssertEqual(accounts[1]["balance"] as? String, "40")
        _ = try reconcile(["expected_balance": "110", "target_balance": "90", "dry_run": false])
        let ledger = try read()
        XCTAssertEqual(ledger.balance(ledger.accounts[0], through: date), 90)
        XCTAssertEqual(ledger.balance(ledger.accounts[0], through: Dates.parse("2026-12-01")!), 60)
        XCTAssertEqual(ledger.accounts[0].openingBalance, 100)
    }
    func testStalePreviewAndInvalidRequestsSaveNothing() throws {
        _ = try reconcile()
        _ = try LedgerFile.mutate(at: file) { ledger in
            ledger.transactions.append(Transaction(date: date, merchant: "Concurrent purchase", amount: -1, accountID: ledger.accounts[0].id))
        }
        let before = try Data(contentsOf: file)
        let invalid: [[String: Any]] = [[:], ["currency": "EUR"], ["type": "income"], ["type": "transfer"], ["category": "Зарплата"], ["category": "Unknown"], ["note": ""], ["target_balance": "80.001"], ["date": "2026-02-30"], ["account": "Unknown"]]
        XCTAssertThrowsError(try reconcile(["dry_run": false]))
        for changes in invalid.dropFirst() {
            XCTAssertThrowsError(try reconcile(["expected_balance": "99", "dry_run": false].merging(changes) { _, new in new }))
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
    func testIncomeNoOpAndRolledBackRequestAreExplicit() throws {
        let unchanged = try reconcile(["target_balance": "100", "dry_run": false])
        XCTAssertEqual(unchanged["imported"] as? Int, 0)
        XCTAssertEqual(try read().transactions.count, 0)
        _ = try reconcile(["target_balance": "120", "type": "income", "category": "Зарплата", "dry_run": false])
        var ledger = try read()
        XCTAssertEqual(ledger.transactions[0].amount, 20)
        XCTAssertEqual(ledger.summary(in: date).income, 20)
        _ = try ledger.rollbackImport(ledger.importHistory[0].id)
        try LedgerFile.save(ledger, to: file)
        let before = try Data(contentsOf: file)
        XCTAssertThrowsError(try reconcile(["target_balance": "120", "type": "income", "category": "Зарплата", "dry_run": false]))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
    func testReconciliationIsNotRepricedWhenPurchaseFeeChanges() throws {
        _ = try LedgerFile.mutate(at: file) { try $0.setPurchaseFee(2, accountID: $0.accounts[0].id) }
        _ = try reconcile(["dry_run": false])
        _ = try LedgerFile.mutate(at: file) { try $0.setPurchaseFee(5, accountID: $0.accounts[0].id) }
        let ledger = try read()
        XCTAssertEqual(ledger.transactions[0].amount, -20)
        XCTAssertNil(ledger.transactions[0].sameCurrencyFee)
        XCTAssertEqual(ledger.importHistory[0].transactions[0].amount, -20)
        XCTAssertEqual(ledger.balance(ledger.accounts[0], through: date), 80)
    }
    func testConcurrentDuplicateCommitsCreateOneTransaction() throws {
        let target = file
        let failures = OSAllocatedUnfairLock(initialState: 0)
        // Precompute outside the @Sendable worker to avoid capturing XCTestCase.
        let values = args(["dry_run": false])
        let payload = try JSONSerialization.data(withJSONObject: values)
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            do {
                let arguments = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                _ = try MoraAutomation(fileURL: target).run("reconcile_balance", arguments: arguments)
            } catch { failures.withLock { $0 += 1 } }
        }
        XCTAssertEqual(failures.withLock { $0 }, 0)
        XCTAssertEqual(try read().transactions.count, 1)
        XCTAssertEqual(try read().importHistory.count, 1)
    }
}

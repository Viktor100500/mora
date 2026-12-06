import XCTest
@testable import FinanceCore

final class AccountCorrectionTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("ledger.json") }
    private var automation: MoraAutomation { MoraAutomation(fileURL: file) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MoraAccountCorrections-\(UUID())")
        _ = try automation.run("create_account", arguments: ["name": "New bank", "currency": "RSD", "opening_balance": "780155.95", "kind": "checking"])
        _ = try automation.run("create_account", arguments: ["name": "Old bank", "currency": "RSD", "opening_balance": "1000", "kind": "checking"])
        _ = try LedgerFile.mutate(at: file) { ledger in
            ledger.accounts[1].archived = true
            ledger.transactions = [Transaction(date: Dates.parse("2026-11-30")!, merchant: "Shop", amount: -100, accountID: ledger.accounts[0].id)]
        }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func read() throws -> Ledger { try LedgerFile.decode(Data(contentsOf: file)) }
    private func update(_ values: [String: Any]) throws -> [String: Any] {
        try automation.run("update_account", arguments: ["request_id": "fix"].merging(values) { _, new in new })
    }

    func testOpeningBalancePreviewsThenSavesAndKeepsHistory() throws {
        let before = try Data(contentsOf: file)
        let preview = try update(["account": "New bank", "expected_opening_balance": "780155.95", "opening_balance": "0"])
        XCTAssertEqual(preview["saved"] as? Bool, false)
        XCTAssertEqual(preview["balance_before"] as? String, "780055.95")
        XCTAssertEqual(preview["balance"] as? String, "-100")
        XCTAssertEqual(try Data(contentsOf: file), before)

        let saved = try update(["account": "New bank", "expected_opening_balance": "780155.95", "opening_balance": "0", "dry_run": false])
        XCTAssertEqual(saved["updated"] as? Bool, true)
        let ledger = try read()
        XCTAssertEqual(ledger.accounts[0].openingBalance, 0)
        XCTAssertEqual(ledger.transactions.count, 1)
        XCTAssertNotNil(ledger.changeHistory, "The correction must be undoable")
        // Retrying an applied change is harmless; a different stale value is rejected.
        let retry = try update(["account": "New bank", "expected_opening_balance": "780155.95", "opening_balance": "0", "dry_run": false])
        XCTAssertEqual(retry["updated"] as? Bool, false)
        XCTAssertThrowsError(try update(["account": "New bank", "expected_opening_balance": "5", "opening_balance": "7", "dry_run": false]))
        XCTAssertEqual(try read().accounts[0].openingBalance, 0)
    }

    func testArchivedAccountCanBeOpenedForEntriesAndArchivedAgain() throws {
        let entry: [String: Any] = ["date": "2026-11-26", "merchant": "Cash deposit", "amount": "-500", "currency": "RSD",
                                    "account": "Old bank", "type": "transfer", "to_account": "New bank", "to_amount": "500"]
        XCTAssertThrowsError(try automation.run("add_entries", arguments: ["request_id": "deposit", "entries": [entry]]))
        _ = try update(["account": "Old bank", "expected_opening_balance": "1000", "archived": false, "dry_run": false])
        _ = try automation.run("add_entries", arguments: ["request_id": "deposit", "entries": [entry]])
        let restored = try update(["account": "Old bank", "expected_opening_balance": "1000", "archived": true, "dry_run": false])
        XCTAssertEqual(restored["archived"] as? Bool, true)
        XCTAssertEqual(restored["balance"] as? String, "500")
        let ledger = try read()
        XCTAssertTrue(ledger.accounts[1].archived)
        XCTAssertEqual(ledger.accounts[1].openingBalance, 1000)
    }

    func testRenameKeepsEntriesAndRejectsTakenNames() throws {
        XCTAssertThrowsError(try update(["account": "New bank", "expected_opening_balance": "780155.95", "new_name": "old BANK", "dry_run": false]))
        let preview = try update(["account": "New bank", "expected_opening_balance": "780155.95", "new_name": "Renamed bank"])
        XCTAssertEqual(preview["account"] as? String, "Renamed bank")
        XCTAssertEqual(try read().accounts[0].name, "New bank")
        let saved = try update(["account": "New bank", "expected_opening_balance": "780155.95", "new_name": "Renamed bank", "dry_run": false])
        XCTAssertEqual(saved["account_before"] as? String, "New bank")
        XCTAssertEqual(saved["balance"] as? String, "780055.95")
        // A retry finds the account under its new name and changes nothing.
        let retry = try update(["account": "New bank", "expected_opening_balance": "780155.95", "new_name": "Renamed bank", "dry_run": false])
        XCTAssertEqual(retry["updated"] as? Bool, false)
        let ledger = try read()
        XCTAssertEqual(ledger.accounts[0].name, "Renamed bank")
        XCTAssertEqual(ledger.transactions[0].accountID, ledger.accounts[0].id)
    }

    func testInvalidRequestsChangeNothing() throws {
        let before = try Data(contentsOf: file)
        XCTAssertThrowsError(try update(["account": "Missing", "expected_opening_balance": "0", "opening_balance": "1", "dry_run": false]))
        XCTAssertThrowsError(try update(["account": "New bank", "expected_opening_balance": "780155.95", "dry_run": false]))
        XCTAssertThrowsError(try update(["account": "New bank", "expected_opening_balance": "780155.95", "opening_balance": "0.001", "dry_run": false]))
        XCTAssertThrowsError(try update(["account": "New bank", "expected_opening_balance": "780155.95", "archived": "yes", "dry_run": false]))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
}

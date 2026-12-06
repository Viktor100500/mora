import XCTest
@testable import FinanceCore

final class EntryCorrectionTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("ledger.json") }
    private var automation: MoraAutomation { MoraAutomation(fileURL: file) }
    private let date = Dates.parse("2026-11-13")!
    private var converted: Transaction!
    private var sameCurrency: Transaction!
    private var plain: Transaction!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MoraCorrections-\(UUID())")
        _ = try automation.run("create_account", arguments: ["name": "Card", "currency": "USD", "opening_balance": "100", "kind": "checking"])
        _ = try automation.run("create_account", arguments: ["name": "Cash", "currency": "USD", "opening_balance": "50", "kind": "cash"])
        _ = try LedgerFile.mutate(at: file) { ledger in
            ledger.preferences.baseCurrency = "USD"; ledger.preferences.rates = ["USD": 1]
            ledger.accounts[0].conversionFeePercent = 1; ledger.accounts[0].sameCurrencyFeePercent = 2
            let card = ledger.accounts[0].id, cash = ledger.accounts[1].id
            var foreign = Transaction(date: date.addingTimeInterval(39_600), merchant: "Maxi", amount: -6.74, accountID: card)
            foreign.conversion = CardConversion(originalAmount: -709, originalCurrency: "RSD", accountCurrency: "USD",
                                                rate: Decimal(string: "0.00941")!, date: date, bankFeePercent: 1)
            var dollars = Transaction(date: date.addingTimeInterval(39_600), merchant: "Airport food", amount: -32.64, accountID: card)
            dollars.sameCurrencyFee = SameCurrencyFee(originalAmount: -32, percent: 2)
            let cashEntry = Transaction(date: date, merchant: "Office", amount: -43.7, accountID: cash)
            ledger.transactions = [foreign, dollars, cashEntry]
            converted = foreign; sameCurrency = dollars; plain = cashEntry
        }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func read() throws -> Ledger { try LedgerFile.decode(Data(contentsOf: file)) }
    private func stored(_ id: UUID) throws -> Transaction { try XCTUnwrap(read().transactions.first { $0.id == id }) }
    private func update(_ changes: [[String: Any]], dryRun: Bool) throws -> [String: Any] {
        try automation.run("update_entries", arguments: ["request_id": "fix", "changes": changes, "dry_run": dryRun])
    }

    func testStatementAmountKeepsPurchaseCurrencyAndIsNotRepricedByLaterFeeChanges() throws {
        let change: [String: Any] = ["id": converted.id.uuidString, "expected_amount": "-6.74", "amount": "-6.81"]
        let before = try Data(contentsOf: file)
        let preview = try update([change], dryRun: true)
        XCTAssertEqual(preview["saved"] as? Bool, false)
        XCTAssertEqual(preview["updated"] as? Int, 1)
        XCTAssertEqual(try Data(contentsOf: file), before)

        _ = try update([change], dryRun: false)
        let value = try stored(converted.id)
        XCTAssertEqual(value.amount, Decimal(string: "-6.81"))
        let conversion = try XCTUnwrap(value.conversion)
        XCTAssertEqual(conversion.originalAmount, -709)
        XCTAssertEqual(conversion.originalCurrency, "RSD")
        XCTAssertTrue(conversion.isStatement)
        XCTAssertNil(conversion.bankFeePercent)
        XCTAssertEqual(try conversion.convertedAmount(), Decimal(string: "-6.81"))
        XCTAssertTrue(value.note.contains("Сумма по выписке банка"))
        XCTAssertNotNil(try read().changeHistory, "The correction must be undoable")

        // Changing the account fee reprices Visa estimates but never a statement amount.
        _ = try LedgerFile.mutate(at: file) { ledger in try ledger.setConversionFee(2, accountID: ledger.accounts[0].id) }
        XCTAssertEqual(try stored(converted.id).amount, Decimal(string: "-6.81"))
        // A statement rate never becomes a cached Visa estimate.
        XCTAssertNil(CardConversion.savedVisaConversion(amount: -1, from: "RSD", to: "USD", date: date, transactions: try read().transactions))
    }

    func testSameCurrencyFeeIsSplitSoTheChargedTotalMatchesAndStaysStable() throws {
        _ = try update([["id": sameCurrency.id.uuidString, "expected_amount": "-32.64", "amount": "-35.72",
                         "date": "2026-11-08", "merchant": "Global Bazaar"]], dryRun: false)
        let value = try stored(sameCurrency.id)
        XCTAssertEqual(value.amount, Decimal(string: "-35.72"))
        XCTAssertEqual(value.merchant, "Global Bazaar")
        XCTAssertEqual(Dates.string(value.date), "2026-11-08")
        XCTAssertEqual(value.date.timeIntervalSince(Calendar.current.startOfDay(for: value.date)), 39_600, accuracy: 1)
        let fee = try XCTUnwrap(value.sameCurrencyFee)
        XCTAssertEqual(fee.percent, 2)
        XCTAssertEqual(fee.originalAmount, Decimal(string: "-35.02"))
        // Re-applying the account fee, as an edit in the app does, keeps the same total.
        XCTAssertEqual(try read().applyingPurchaseFee(to: value).amount, Decimal(string: "-35.72"))
    }

    func testAmountsThatNeedARoundingAdjustmentStillMatchExactly() throws {
        let card = try XCTUnwrap(read().accounts.first)
        for cents in 1...5000 {
            let amount = -Decimal(cents) / 100
            var value = sameCurrency!
            value = try MoraAutomation.charging(value, amount, account: card)
            XCTAssertEqual(try value.sameCurrencyFee?.chargedAmount(currency: "USD"), amount, "\(amount)")
        }
    }

    func testStaleExpectedAmountWrongSignAndTransfersAreRejectedAtomically() throws {
        let before = try Data(contentsOf: file)
        XCTAssertThrowsError(try update([["id": plain.id.uuidString, "expected_amount": "-40", "amount": "-41"]], dryRun: false))
        XCTAssertThrowsError(try update([["id": plain.id.uuidString, "expected_amount": "-43.7", "amount": "41"]], dryRun: false))
        XCTAssertThrowsError(try update([["id": plain.id.uuidString, "expected_amount": "-43.7", "amount": "-41.001"]], dryRun: false))
        XCTAssertThrowsError(try update([["id": UUID().uuidString, "expected_amount": "-1", "amount": "-2"]], dryRun: false))
        XCTAssertThrowsError(try update([["id": plain.id.uuidString, "expected_amount": "-43.7"]], dryRun: false))
        // One bad change saves nothing from the batch.
        XCTAssertThrowsError(try update([["id": converted.id.uuidString, "expected_amount": "-6.74", "amount": "-6.81"],
                                         ["id": plain.id.uuidString, "expected_amount": "-1", "amount": "-2"]], dryRun: false))
        XCTAssertEqual(try Data(contentsOf: file), before)

        _ = try LedgerFile.mutate(at: file) { ledger in
            ledger.transactions.append(Transaction(date: date, merchant: "Move", amount: -10, accountID: ledger.accounts[0].id,
                                                   kind: .transfer, destinationAccountID: ledger.accounts[1].id, destinationAmount: 10))
        }
        let transfer = try XCTUnwrap(read().transactions.last)
        XCTAssertThrowsError(try update([["id": transfer.id.uuidString, "expected_amount": "-10", "amount": "-11"]], dryRun: false))
    }

    func testRetryingAnAppliedCorrectionIsHarmless() throws {
        let change: [String: Any] = ["id": plain.id.uuidString, "expected_amount": "-43.7", "amount": "-45"]
        _ = try update([change], dryRun: false)
        let saved = try Data(contentsOf: file)
        let retry = try update([change], dryRun: false)
        XCTAssertEqual(retry["updated"] as? Int, 0)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertEqual(try stored(plain.id).amount, -45)
    }

    func testDeletePreviewsThenRemovesOnlyConfirmedEntriesAndIsUndoable() throws {
        let request: [String: Any] = ["request_id": "remove", "entries": [["id": plain.id.uuidString, "expected_amount": "-43.7"]]]
        let before = try Data(contentsOf: file)
        let preview = try automation.run("delete_entries", arguments: request)
        XCTAssertEqual(preview["deleted"] as? Int, 1)
        XCTAssertEqual(try Data(contentsOf: file), before)

        var stale = request; stale["entries"] = [["id": plain.id.uuidString, "expected_amount": "-40"]]; stale["dry_run"] = false
        XCTAssertThrowsError(try automation.run("delete_entries", arguments: stale))
        XCTAssertEqual(try Data(contentsOf: file), before)

        var commit = request; commit["dry_run"] = false
        let result = try automation.run("delete_entries", arguments: commit)
        XCTAssertEqual(result["saved"] as? Bool, true)
        let ledger = try read()
        XCTAssertEqual(ledger.transactions.map(\.id), [converted.id, sameCurrency.id])
        XCTAssertEqual(ledger.balance(ledger.accounts[1], through: date), 50)
        // Deleting again reports the missing entry instead of silently succeeding.
        XCTAssertThrowsError(try automation.run("delete_entries", arguments: commit))
        let restored = try LedgerFile.undo(at: file, expected: ledger)
        XCTAssertEqual(restored.transactions.count, 3)
    }
}

import XCTest
@testable import FinanceCore

final class CaptureConflictTests: XCTestCase {
    private func fixture(booked: Bool = true, sameAccount: Bool = false) throws -> (Ledger, CloudCapture) {
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "Wise", currency: "USD", openingBalance: 20),
                           Account(name: "Raiffeisen", currency: "EUR", openingBalance: 100, conversionFeePercent: 1)]
        let first = UUID(), second = UUID()
        let at = "2026-11-30T21:12:12Z"
        var options: [[String: Any]] = [
            ["id": first.uuidString, "merchant": "Wholefds Usq 101 4 Union", "amount": "$13.08", "currency": "USD",
             "account_id": ledger.accounts[0].id.uuidString, "date": at, "label": "iPhone 13 mini", "card": "Wise Card"],
            ["id": second.uuidString, "merchant": "Wholefds Usq 10162", "amount": "$13.08", "currency": "USD",
             "account_id": ledger.accounts[sameAccount ? 0 : 1].id.uuidString, "date": "2026-11-30T21:12:27Z", "label": "iPhone 13 mini", "card": "Visa Debit"]
        ]
        if booked {
            var tx = Transaction(date: Dates.parse("2026-11-30")!, merchant: "Whole Foods", amount: Decimal(string: "-13.08")!, accountID: ledger.accounts[0].id)
            tx.id = first; tx.externalID = "wallet:" + first.uuidString.lowercased()
            ledger.transactions = [tx]
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            options[0]["transaction"] = try JSONSerialization.jsonObject(with: encoder.encode(tx))
        }
        let data: [String: Any] = ["id": first.uuidString, "merchant": "Whole Foods", "amount": "$13.08", "currency": "USD",
            "account_id": ledger.accounts[0].id.uuidString, "date": at, "label": "iPhone 13 mini",
            "potential_duplicate": ["id": UUID().uuidString, "revision": 3, "candidates": options]]
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return (ledger, try decoder.decode(CloudCapture.self, from: JSONSerialization.data(withJSONObject: data)))
    }

    func testConflictNeverAutoBooksEvenIfRepresentativeIsAlreadyInLedger() async throws {
        let (ledger, capture) = try fixture()
        XCTAssertFalse(WalletReviewDraft.canBookAutomatically(capture, in: ledger))
        let tx = try await WalletReviewDraft.automaticTransaction(for: capture, in: ledger) { _, _, _, _ in
            XCTFail("An unresolved question must not fetch a rate")
            throw LedgerError.invalid("Unexpected quote")
        }
        XCTAssertNil(tx)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(CloudCapture.self, from: encoder.encode(capture)), capture, "cached review survives restart on either platform")
    }

    func testChooseRaiffeisenQuotesOriginalUSDAndAppliesItsOnePercentFeeOnce() async throws {
        let (ledger, capture) = try fixture()
        let question = try XCTUnwrap(capture.potential_duplicate)
        let selected = question.candidates[1]
        let transactions = try await question.transactions(keeping: selected.id, in: ledger) { amount, from, to, date in
            XCTAssertEqual(amount, Decimal(string: "-13.08"))
            XCTAssertEqual(from, "USD"); XCTAssertEqual(to, "EUR")
            return CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to,
                                  rate: Decimal(string: "0.915330892")!, date: date, provider: "Visa")
        }
        XCTAssertEqual(transactions.count, 1)
        XCTAssertEqual(transactions.first?.accountID, ledger.accounts[1].id)
        XCTAssertEqual(transactions.first?.amount, Decimal(string: "-12.09"))
        XCTAssertEqual(transactions.first?.conversion?.bankFeePercent, 1)
        XCTAssertEqual(transactions.first?.id, selected.id)
    }

    func testChooseBookedWiseKeepsItsExactAmountWithoutFetchingOrRecreating() async throws {
        let (ledger, capture) = try fixture()
        let question = try XCTUnwrap(capture.potential_duplicate)
        let transactions = try await question.transactions(keeping: question.candidates[0].id, in: ledger) { _, _, _, _ in
            XCTFail("Already booked purchases need no quote")
            throw LedgerError.invalid("Unexpected quote")
        }
        XCTAssertTrue(transactions.isEmpty)
        let request = CloudResolveCaptureConflict(household: UUID(), conflict: question, keep: question.candidates[0].id, transactions: transactions)
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(data["p_revision"] as? Int, 3)
        XCTAssertEqual(data["p_keep_all"] as? Bool, false)
        XCTAssertEqual(data["p_keep_capture_id"] as? String, question.candidates[0].id.uuidString)
    }

    func testKeepAllPreparesOnlyUnbookedCandidatesAndEncodesExplicitNull() async throws {
        let (ledger, capture) = try fixture(booked: false)
        let question = try XCTUnwrap(capture.potential_duplicate)
        let transactions = try await question.transactions(keeping: nil, in: ledger) { amount, from, to, date in
            XCTAssertEqual(to, "EUR")
            return CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to,
                                  rate: Decimal(string: "0.915330892")!, date: date, provider: "Visa")
        }
        XCTAssertEqual(transactions.count, 2)
        XCTAssertEqual(transactions[0].amount, Decimal(string: "-13.08"))
        XCTAssertEqual(transactions[1].amount, Decimal(string: "-12.09"))
        let request = CloudResolveCaptureConflict(household: UUID(), conflict: question, keep: nil, transactions: transactions)
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertTrue(data["p_keep_capture_id"] is NSNull)
        XCTAssertEqual(data["p_keep_all"] as? Bool, true)
    }

    func testSameAccountQuestionNeverAutoBooksAndKeepsSeparateCandidateIdentities() async throws {
        let (ledger, capture) = try fixture(booked: false, sameAccount: true)
        XCTAssertFalse(WalletReviewDraft.canBookAutomatically(capture, in: ledger))
        let question = try XCTUnwrap(capture.potential_duplicate)
        let transactions = try await question.transactions(keeping: nil, in: ledger) { _, _, _, _ in
            XCTFail("Same-currency candidates need no exchange quote")
            throw LedgerError.invalid("Unexpected quote")
        }
        XCTAssertEqual(transactions.count, 2)
        XCTAssertEqual(Set(transactions.map(\.id)), Set(question.candidates.map(\.id)))
        XCTAssertTrue(transactions.allSatisfy { $0.accountID == ledger.accounts[0].id })
        XCTAssertTrue(transactions.allSatisfy { $0.amount == Decimal(string: "-13.08")! })
        let selected = question.candidates[1]
        let one = try await question.transactions(keeping: selected.id, in: ledger) { _, _, _, _ in
            XCTFail("Selecting one candidate must not request a rate")
            throw LedgerError.invalid("Unexpected quote")
        }
        XCTAssertEqual(one.map(\.id), [selected.id])
    }

    func testUnavailableRateDoesNotChangeLedgerOrProduceAResolution() async throws {
        let (ledger, capture) = try fixture()
        let question = try XCTUnwrap(capture.potential_duplicate)
        do {
            _ = try await question.transactions(keeping: question.candidates[1].id, in: ledger) { _, _, _, _ in
                throw LedgerError.invalid("Rate unavailable")
            }
            XCTFail("A missing rate must leave the question open")
        } catch { XCTAssertEqual(ledger.transactions.count, 1) }
        do {
            _ = try await question.transactions(keeping: UUID(), in: ledger) { _, _, _, _ in
                throw LedgerError.invalid("Unexpected quote")
            }
            XCTFail("A selection must belong to the current question")
        } catch { }
    }
}

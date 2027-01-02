import XCTest
import FinanceCore
@testable import MoraiOS

final class BankAlertLogTests: XCTestCase {
    private var directory: URL!
    private var templates: URL!
    private let start = Date(timeIntervalSince1970: 1_793_000_000)
    private let sms = """
        Koriscenje kartice 4054**5109
        Datum: 04.11.2026 22:07:20
        Iznos: 8,40 USD
        Raspolozivo: 3.195,32 EUR
        Mesto: NJT BUS MY-TIX NEWARK US
        """

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appending(path: "BankAlerts-\(UUID().uuidString)")
        templates = directory.appending(path: "templates.json")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func testCloudDuplicateUpdatesOriginalJournalAndStopsReview() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var alert = BankAlert(receivedAt: Date(), source: "Issuer", text: "Original notification", state: .delivered)
        alert.wallet = true
        try BankAlertLog.save(alert, in: directory)
        let transaction = UUID()
        let object: [String: Any] = ["id": UUID().uuidString, "event_id": alert.id.uuidString,
            "transaction_id": transaction.uuidString, "merchant": "Chapel", "date": "2026-11-23T18:52:57Z"]
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let duplicate = try decoder.decode(CloudCaptureDuplicate.self, from: JSONSerialization.data(withJSONObject: object))
        BankAlertDelivery.reconcileDuplicates([duplicate], in: directory)
        let saved = try XCTUnwrap(BankAlertLog.alerts(in: directory).first)
        XCTAssertEqual(saved.state, .duplicate)
        XCTAssertEqual(saved.duplicateTransactionID, transaction)
        XCTAssertEqual(saved.text, alert.text)
        XCTAssertFalse(saved.needsUser)
        XCTAssertEqual(AutomationJournal.duplicateNote(for: saved, alerts: [saved]), L("Дубль: покупка уже есть в общей базе"))
    }

    func testCodesAreLoggedWithoutTheirText() throws {
        let alert = try BankAlertLog.record(text: "Your verification code is 552901. Do not share it.", source: "Chase",
                                            sending: true, at: start, directory: directory, templates: [], walletRuns: [])
        XCTAssertEqual(alert.state, .ignored)
        XCTAssertEqual(alert.ignoredReason, .oneTimeCode)
        XCTAssertEqual(BankAlertLog.alerts(in: directory).first?.text, "")
    }

    private let notification = """
        Transakcija je izvršena
        Karticom 4000****1234, iznos: 1.00 USD, 01.02.2026, Google YouTubePremium Mountain. Trenutno raspolozivo: 100,00 EUR 500,00 RSD .
        """
    private let sender = WalletSender(projectURL: URL(string: "https://example.supabase.co")!, publicKey: "sb_publishable_test",
                                      token: String(repeating: "a", count: 64), tokenID: UUID(), householdID: UUID(), label: "Test iPhone")

    private func push(_ text: String, after seconds: TimeInterval = 0, source: String = "Test Bank") throws -> BankAlert {
        try BankAlertLog.record(text: text, source: source, channel: .notification, sending: true,
                                at: start.addingTimeInterval(seconds), directory: directory,
                                templates: BankAlertLog.templates(in: templates), walletRuns: [])
    }

    func testRepeatedNotificationWithUnicodeVariantsHasOneReviewAndOneDelivery() async throws {
        var first = try push(notification)
        let repeatAlert = try push(notification.decomposedStringWithCanonicalMapping)
        XCTAssertEqual(first.state, .review)
        XCTAssertEqual(repeatAlert.state, .duplicate)
        XCTAssertEqual(repeatAlert.sameAs, first.id)
        first.customMerchant = "YouTube Premium"
        let event = first.id.uuidString.lowercased()
        let delivery = BankAlertDelivery(directory: directory, templatesFile: templates) { request in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(body["p_merchant"], "YouTube Premium")
            XCTAssertEqual(body["p_event_id"], event)
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"state":"pending"}"#.utf8), response)
        }
        let learned = try await delivery.confirm(first, rememberName: true, sender: sender)
        XCTAssertTrue(learned)
        let third = try push(notification, after: 2)
        XCTAssertEqual(third.state, .duplicate)
        XCTAssertEqual(third.sameAs, first.id)
        XCTAssertEqual(BankAlertLog.alerts(in: directory).map(\.attempts).reduce(0, +), 1)
        let next = try push(notification.replacingOccurrences(of: "1.00 USD", with: "2.00 USD"), after: 500)
        XCTAssertEqual(next.state, .waiting)
        XCTAssertEqual(next.purchaseMerchant, "YouTube Premium")
        XCTAssertEqual(next.merchant, "Google YouTubePremium Mountain")
        XCTAssertEqual(next.amount, "2")
        let shop = try push(notification.replacingOccurrences(of: next.merchant, with: "Google Books"), after: 700)
        XCTAssertEqual(shop.purchaseMerchant, "Google Books")
        XCTAssertEqual(shop.state, .waiting)
        XCTAssertNil(try push(notification, source: "Other Bank").customMerchant)
        try BankMerchantNames.save(nil, for: next, in: directory)
        XCTAssertNil(try push(notification, after: 900).customMerchant)
    }

    func testSameFormatAndPriceDoNotHideAnotherBalanceOrLaterPurchase() throws {
        let first = try push(notification)
        let differentBalance = try push(notification.replacingOccurrences(of: "100,00", with: "99,00"), after: 1)
        let later = try push(notification, after: 10)
        XCTAssertEqual([first.state, differentBalance.state, later.state], [.review, .review, .review])
    }

    func testLegacyDoubleReviewCannotSendTwiceOrRememberOneOffName() async throws {
        var first = try push(notification)
        var legacy = first
        legacy.id = UUID()
        legacy.text = notification.decomposedStringWithCanonicalMapping
        try BankAlertLog.save(legacy, in: directory)
        first.customMerchant = "One time"
        let delivery = BankAlertDelivery(directory: directory, templatesFile: templates) { request in
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"state":"recorded"}"#.utf8), response)
        }
        _ = try await delivery.confirm(first, rememberName: false, sender: sender)
        _ = try await delivery.confirm(legacy, rememberName: false, sender: sender)
        let saved = BankAlertLog.alerts(in: directory)
        XCTAssertEqual(saved.first { $0.id == legacy.id }?.sameAs, first.id)
        XCTAssertEqual(saved.first { $0.id == first.id }?.purchaseMerchant, "One time")
        XCTAssertEqual(saved.map(\.attempts).reduce(0, +), 1)
        XCTAssertNil(try push(notification, after: 60).customMerchant)
    }

    func testAlreadyQueuedCopiesKeepOneEventAcrossRetry() async throws {
        var first = try push(notification)
        first.state = .waiting
        first.attempts = 1
        first.receivedAt = start.addingTimeInterval(1)
        var second = first
        second.id = UUID()
        second.receivedAt = start
        second.attempts = 0
        try BankAlertLog.save(first, in: directory)
        try BankAlertLog.save(second, in: directory)
        let event = first.id.uuidString.lowercased()
        let delivery = BankAlertDelivery(directory: directory, templatesFile: templates) { request in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(body["p_event_id"], event)
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"state":"recorded"}"#.utf8), response)
        }
        await delivery.deliverWaiting(with: sender)
        let saved = BankAlertLog.alerts(in: directory)
        XCTAssertEqual(saved.first { $0.id == second.id }?.sameAs, first.id)
        XCTAssertEqual(saved.first { $0.id == first.id }?.state, .delivered)
    }

    func testNewFormatWaitsForReviewThenLearnedFormatIsSent() throws {
        let first = try BankAlertLog.record(text: sms, source: "Raiffeisen", sending: true, at: start, directory: directory,
                                            templates: [], walletRuns: [])
        XCTAssertEqual(first.state, .review)
        XCTAssertEqual(first.card, "Raiffeisen ··5109")
        XCTAssertEqual(first.amount, "8.4")
        XCTAssertEqual(first.currency, "USD")

        let parsed = try XCTUnwrap(first.parsed)
        XCTAssertNotNil(try BankAlertLog.learn(from: first.text, source: first.source, parsed: parsed, in: templates))
        let next = try BankAlertLog.record(text: sms.replacingOccurrences(of: "8,40", with: "2,90"), source: "Raiffeisen", sending: true,
                                           at: start.addingTimeInterval(3600), directory: directory,
                                           templates: BankAlertLog.templates(in: templates), walletRuns: [])
        XCTAssertEqual(next.state, .waiting)
        XCTAssertEqual(next.amount, "2.9")
        XCTAssertEqual(next.merchant, "NJT BUS MY-TIX NEWARK")
    }

    func testLearningAFormatSendsEarlierMessagesOfThatFormat() throws {
        let first = try BankAlertLog.record(text: sms, source: "Raiffeisen", sending: true, at: start, directory: directory,
                                            templates: [], walletRuns: [])
        let second = try BankAlertLog.record(text: sms.replacingOccurrences(of: "8,40", with: "2,90"), source: "Raiffeisen",
                                             sending: true, at: start.addingTimeInterval(600), directory: directory,
                                             templates: [], walletRuns: [])
        let other = try BankAlertLog.record(text: "Purchase 5.00 USD at Corner Shop, card *1234", source: "Chase", sending: true,
                                            at: start.addingTimeInterval(700), directory: directory, templates: [], walletRuns: [])
        XCTAssertEqual([second.state, other.state], [.review, .review])

        var confirmed = first; confirmed.state = .waiting
        try BankAlertLog.save(confirmed, in: directory)
        XCTAssertNotNil(try BankAlertLog.learn(from: first.text, source: first.source, parsed: XCTUnwrap(first.parsed), in: templates))
        BankAlertLog.applyTemplates(sending: true, directory: directory, templates: BankAlertLog.templates(in: templates), walletRuns: [])

        let saved = Dictionary(uniqueKeysWithValues: BankAlertLog.alerts(in: directory).map { ($0.id, $0) })
        XCTAssertEqual(saved[second.id]?.state, .waiting)
        XCTAssertEqual(saved[second.id]?.amount, "2.9")
        XCTAssertEqual(saved[second.id]?.card, "Raiffeisen ··5109")
        XCTAssertEqual(saved[other.id]?.state, .review, "another bank's format still waits for its own check")
    }

    func testSamePurchaseFromWalletIsNotSentTwice() throws {
        let parsed = try XCTUnwrap(BankAlertLog.record(text: sms, source: "Raiffeisen", sending: false, at: start, directory: directory,
                                                       templates: [], walletRuns: []).parsed)
        let template = try XCTUnwrap(BankMessageTemplate(learningFrom: BankMessage.normalized(sms), sender: "Raiffeisen", parsed: parsed))
        let wallet = WalletRun(receivedAt: start.addingTimeInterval(-40), amount: "$8.40", merchant: "NJ Transit", card: "Raiffeisen Visa")
        let alert = try BankAlertLog.record(text: sms, source: "Raiffeisen", sending: true, at: start, directory: directory,
                                            templates: [template], walletRuns: [wallet])
        XCTAssertEqual(alert.state, .duplicate)
    }

    func testWalletPurchaseAfterAMessageIsKeptOnce() throws {
        let wallet = directory.appending(path: "wallet")
        var sent = BankAlert(receivedAt: start, source: "Raiffeisen", text: sms, state: .delivered)
        sent.amount = "8.4"; sent.currency = "USD"
        var waiting = BankAlert(receivedAt: start.addingTimeInterval(5), source: "Bybit", text: "x", state: .waiting)
        waiting.amount = "3"; waiting.currency = "USD"
        try BankAlertLog.save(sent, in: directory); try BankAlertLog.save(waiting, in: directory)
        let first = try WalletRunLog.record(amount: "$8.40", merchant: "NJ Transit", card: "Raiffeisen Visa", sending: true,
                                            at: start.addingTimeInterval(20), in: wallet)
        let second = try WalletRunLog.record(amount: "$3.00", merchant: "MTA", card: "Bybit", sending: true,
                                             at: start.addingTimeInterval(30), in: wallet)
        BankAlertLog.reconcileWallet(now: start.addingTimeInterval(60), directory: directory, walletDirectory: wallet)

        let runs = WalletRunLog.runs(in: wallet)
        XCTAssertEqual(runs.first { $0.id == first.id }?.delivery, .duplicate, "the message was already sent, so Wallet is not sent again")
        XCTAssertEqual(runs.first { $0.id == second.id }?.delivery, .waiting, "Wallet keeps a purchase whose message was not sent yet")
        let alerts = BankAlertLog.alerts(in: directory)
        XCTAssertEqual(alerts.first { $0.id == waiting.id }?.state, .duplicate)
        XCTAssertEqual(alerts.first { $0.id == waiting.id }?.walletRunID, second.id)

        BankAlertLog.reconcileWallet(now: start.addingTimeInterval(90), directory: directory, walletDirectory: wallet)
        XCTAssertEqual(WalletRunLog.runs(in: wallet).first { $0.id == second.id }?.delivery, .waiting, "a pair is never matched again")
    }

    func testSmsAndAppNotificationOfOnePurchaseAreSentOnce() throws {
        let push = "Plaćanje karticom\n4054**5109 | Iznos 8,40 USD | Gde: NJT BUS MY-TIX NEWARK US | Raspoloživo 3.195,32 EUR"
        let smsFirst = try BankAlertLog.record(text: sms, source: "Raiffeisen", sending: true, at: start, directory: directory,
                                               templates: [], walletRuns: [])
        let pushParsed = try XCTUnwrap(BankAlertLog.record(text: push, source: "Raiffeisen", sending: false,
                                                           at: start.addingTimeInterval(-3600), directory: directory.appending(path: "other"),
                                                           templates: [], walletRuns: []).parsed)
        let template = try XCTUnwrap(BankMessageTemplate(learningFrom: BankMessage.normalized(push), sender: "Raiffeisen", parsed: pushParsed))
        let known = try BankAlertLog.record(text: push, source: "Raiffeisen", sending: true, at: start.addingTimeInterval(4),
                                            directory: directory, templates: [template], walletRuns: [])
        XCTAssertEqual(known.state, .waiting, "the remembered push format is sent")
        let alerts = BankAlertLog.alerts(in: directory)
        XCTAssertEqual(alerts.first { $0.id == smsFirst.id }?.state, .duplicate, "the SMS still waiting for a check gives way")
        XCTAssertEqual(alerts.first { $0.id == smsFirst.id }?.sameAs, known.id)

        let secondRide = try BankAlertLog.record(text: sms.replacingOccurrences(of: "22:07:20", with: "22:09:02"), source: "Raiffeisen",
                                                 sending: true, at: start.addingTimeInterval(120), directory: directory, templates: [], walletRuns: [])
        XCTAssertEqual(secondRide.state, .review, "the same wording twice is two purchases")
    }

    private func matchingAlert(text: String = "Card purchase", offset: TimeInterval = 0) -> BankAlert {
        var alert = BankAlert(receivedAt: start.addingTimeInterval(offset), source: "Raiffeisen", text: text, state: .review)
        alert.amount = "8.4"; alert.currency = "USD"; alert.cardLast4 = "5109"; alert.merchant = "NJT BUS MY-TIX NEWARK"
        return alert
    }

    func testSameAmountCannotHideAnotherBankMerchantCardOrCurrency() throws {
        let original = matchingAlert()
        try BankAlertLog.save(original, in: directory)
        let push = matchingAlert(text: "Plaćanje karticom", offset: 4)
        XCTAssertEqual(BankAlertLog.samePurchase(as: push, in: directory)?.id, original.id)
        let cases: [(String, (inout BankAlert) -> Void)] = [
            ("another bank", { $0.source = "Chase" }),
            ("another merchant", { $0.merchant = "Cafe" }),
            ("another card", { $0.cardLast4 = "1234" }),
            ("another currency", { $0.currency = "EUR" }),
            ("missing source", { $0.source = "" }),
            ("missing merchant", { $0.merchant = "" }),
            ("missing card", { $0.cardLast4 = "" }),
            ("missing currency", { $0.currency = "" }),
            ("another amount", { $0.amount = "8.41" }),
            ("an income", { $0.income = true }),
            ("Wallet notification", { $0.wallet = true }),
            ("same wording", { $0.text = "Card purchase" }),
            ("outside time window", { $0.receivedAt = self.start.addingTimeInterval(601) }),
        ]
        for (label, change) in cases {
            var candidate = push; change(&candidate)
            XCTAssertNil(BankAlertLog.samePurchase(as: candidate, in: directory), label)
        }
    }

    func testIncompleteOrUnsendableOriginalCannotSuppressNewPurchase() throws {
        let push = matchingAlert(text: "Plaćanje karticom", offset: 4)
        let cases: [(String, (inout BankAlert) -> Void)] = [
            ("missing card", { $0.cardLast4 = "" }),
            ("missing currency", { $0.currency = "" }),
            ("missing merchant", { $0.merchant = "" }),
            ("missing bank", { $0.source = "" }),
            ("Wallet notification", { $0.wallet = true }),
            ("logged while sending off", { $0.state = .logged }),
            ("refused by server", { $0.state = .failed }),
            ("skipped", { $0.state = .skipped }),
        ]
        for (index, entry) in cases.enumerated() {
            var original = matchingAlert(); entry.1(&original)
            let folder = directory.appending(path: "case-\(index)")
            try BankAlertLog.save(original, in: folder)
            XCTAssertNil(BankAlertLog.samePurchase(as: push, in: folder), entry.0)
        }
    }

    func testAmbiguousSamePricePurchasesRemainSeparate() throws {
        try BankAlertLog.save(matchingAlert(), in: directory)
        try BankAlertLog.save(matchingAlert(offset: 60), in: directory)
        XCTAssertNil(BankAlertLog.samePurchase(as: matchingAlert(text: "Plaćanje karticom", offset: 90), in: directory))
    }

    func testAlreadyDeliveredPurchaseRetainsItsIdentity() throws {
        var sent = matchingAlert(); sent.state = .delivered
        try BankAlertLog.save(sent, in: directory)
        let push = matchingAlert(text: "Plaćanje karticom", offset: 4)
        XCTAssertEqual(BankAlertLog.samePurchase(as: push, in: directory)?.id, sent.id)
        var sms = sent; sms.state = .duplicate; sms.walletRunID = UUID()
        try BankAlertLog.save(sms, in: directory)
        XCTAssertEqual(BankAlertLog.samePurchase(as: push, in: directory)?.id, sms.id,
                       "a bank message already completed Wallet; its push must not create another purchase")
    }

    func testOldJournalWithoutPairingFieldStillDecodes() throws {
        let alert = matchingAlert()
        try BankAlertLog.save(alert, in: directory)
        let loaded = try XCTUnwrap(BankAlertLog.alerts(in: directory).first)
        XCTAssertEqual(loaded.id, alert.id)
        XCTAssertNil(loaded.sameAs)
    }

    func testSimultaneousSmsAndPushAreRecordedAsOnePair() async throws {
        let delivery = BankAlertDelivery(directory: directory)
        let push = "Plaćanje karticom\n4054**5109 | Iznos 8,40 USD | Gde: NJT BUS MY-TIX NEWARK US"
        let smsText = sms
        async let smsRun = delivery.record(text: smsText, source: "Raiffeisen", sending: true)
        async let pushRun = delivery.record(text: push, source: "Raiffeisen", sending: true)
        _ = try await (smsRun, pushRun)
        let saved = BankAlertLog.alerts(in: directory)
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.filter { $0.state == .review }.count, 1)
        XCTAssertEqual(saved.filter { $0.state == .duplicate }.count, 1)
        let duplicate = try XCTUnwrap(saved.first { $0.state == .duplicate })
        XCTAssertEqual(duplicate.sameAs, saved.first { $0.state == .review }?.id)
    }

    func testDelayedSMSUsesCorroboratedTimeWithoutSuppressingOrChangingTheJournal() throws {
        let paid = try Date("2026-11-04T21:07:17Z", strategy: .iso8601)
        let received = paid.addingTimeInterval(15 * 3600)
        let run = WalletRun(receivedAt: paid, amount: "$8.40", merchant: "NJT BUS MY-TIX", card: "Visa", delivery: .delivered)
        let unrelated = WalletRun(receivedAt: received, amount: "$8.40", merchant: "New purchase", card: "Visa")
        let template = try XCTUnwrap(BankMessageTemplate(learningFrom: sms, sender: "Raiffeisen",
            parsed: XCTUnwrap(BankAlertLog.record(text: sms, source: "Raiffeisen", sending: false, at: paid,
                directory: directory, templates: [], walletRuns: []).parsed)))
        let alert = try BankAlertLog.record(text: sms, source: "Raiffeisen", channel: .sms, sending: true, at: received,
            directory: directory, templates: [template], walletRuns: [run, unrelated])
        XCTAssertEqual(alert.state, .waiting)
        XCTAssertEqual(alert.walletPaymentAt, paid)
        XCTAssertEqual(alert.receivedAt, received)
        let saved = try XCTUnwrap(BankAlertLog.alerts(in: directory).first { $0.id == alert.id })
        let sender = WalletSender(projectURL: URL(string: "https://example.supabase.co")!, publicKey: "sb_publishable_test",
                                  token: String(repeating: "a", count: 64), tokenID: UUID(), householdID: UUID(), label: "Test")
        let data = try XCTUnwrap(BankAlertDelivery.request(for: saved, with: sender).httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(body["p_occurred_at"], paid.ISO8601Format())
        XCTAssertEqual(body["p_source"], "bank_sms")
        XCTAssertEqual(body["p_event_id"], alert.id.uuidString.lowercased())
        XCTAssertNil(BankAlertLog.delayedPayment(for: alert, runs: [run, run]))
        for field in ["amount", "currency", "merchant", "time", "issuer", "channel", "date", "age", "delivery"] {
            var edited = alert, candidate = run
            switch field {
            case "amount": candidate.amount = "$8.41"
            case "currency": candidate.amount = "8.40 EUR"
            case "merchant": candidate.merchant = "NJT OTHER"
            case "time": candidate.receivedAt = paid.addingTimeInterval(300)
            case "issuer": edited.source = "Another Bank"
            case "channel": edited.channel = .notification
            case "date": edited.text += "\nDatum: 04.11.2026 22:07:20"
            case "age": edited.receivedAt = paid.addingTimeInterval(90_000)
            default: candidate.delivery = .failed
            }
            XCTAssertNil(BankAlertLog.delayedPayment(for: edited, runs: [candidate]), field)
        }
    }

    func testRequestSendsCurrencyAndCardName() throws {
        let sender = WalletSender(projectURL: URL(string: "https://example.supabase.co")!, publicKey: "sb_publishable_test",
                                  token: String(repeating: "a", count: 64), tokenID: UUID(), householdID: UUID(), label: "Test iPhone")
        var alert = BankAlert(receivedAt: start, source: "Bybit", text: "", state: .waiting)
        alert.amount = "12.5"; alert.currency = "EUR"; alert.merchant = "LIDL"; alert.cardLast4 = "7788"
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(BankAlertDelivery.request(for: alert, with: sender).httpBody)) as? [String: String])
        XCTAssertEqual(body["p_source"], "bank_notification")
        XCTAssertEqual(body["p_card"], "Bybit ··7788")
        XCTAssertEqual(body["p_currency"], "EUR")
        XCTAssertEqual(body["p_amount"], "12.5")
        XCTAssertEqual(body["p_event_id"], alert.id.uuidString.lowercased())
    }

    func testLegacyWalletNotificationUploadsForSharedReview() async throws {
        let sender = WalletSender(projectURL: URL(string: "https://example.supabase.co")!, publicKey: "sb_publishable_test",
                                  token: String(repeating: "a", count: 64), tokenID: UUID(), householdID: UUID(), label: "Test iPhone")
        var alert = BankAlert(receivedAt: start, source: "Chase", text: "Title: Chase\nSubtitle: Sunday\nBody: $12.50", state: .review)
        alert.wallet = true; alert.amount = "12.5"; alert.currency = "USD"; alert.merchant = "Sunday"
        try BankAlertLog.save(alert, in: directory)
        let eventID = alert.id.uuidString.lowercased()
        let delivery = BankAlertDelivery(directory: directory) { request in
            XCTAssertEqual(request.url?.lastPathComponent, "mora_capture_wallet_review")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(body["p_event_id"], eventID)
            XCTAssertEqual(body["p_merchant"], "Sunday")
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"state":"pending"}"#.utf8), response)
        }
        await delivery.deliverWaiting(with: sender)
        let saved = try XCTUnwrap(BankAlertLog.alerts(in: directory).first)
        XCTAssertEqual(saved.state, .delivered)
        XCTAssertEqual(saved.serverState, "pending")
        XCTAssertEqual(saved.merchant, "Sunday")
        XCTAssertFalse(saved.needsUser)
    }

    func testUnacknowledgedWalletReviewKeepsItsEventAndCannotBeDeletedLocally() async throws {
        let sender = WalletSender(projectURL: URL(string: "https://example.supabase.co")!, publicKey: "sb_publishable_test",
                                  token: String(repeating: "a", count: 64), tokenID: UUID(), householdID: UUID(), label: "Test iPhone")
        var alert = BankAlert(receivedAt: start, source: "Wallet", text: "Subtitle: Sunday\nBody: $33.76", state: .review)
        alert.wallet = true; alert.amount = "33.76"; alert.currency = "USD"; alert.merchant = "Sunday"
        try BankAlertLog.save(alert, in: directory)
        let eventID = alert.id.uuidString.lowercased()
        let delivery = BankAlertDelivery(directory: directory) { request in
            XCTAssertEqual(request.url?.lastPathComponent, "mora_capture_wallet_review")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(body["p_event_id"], eventID)
            XCTAssertEqual(body["p_merchant"], "Sunday")
            XCTAssertEqual(body["p_card"], "")
            throw URLError(.timedOut)
        }
        await delivery.deliverWaiting(with: sender)
        let deleted = await delivery.skip(alert.id)
        XCTAssertFalse(deleted, "a lost response may already have created the shared review")
        await delivery.deliverWaiting(with: sender)
        let saved = try XCTUnwrap(BankAlertLog.alerts(in: directory).first)
        XCTAssertEqual(saved.state, .review)
        XCTAssertEqual(saved.attempts, 2)
        XCTAssertEqual(saved.merchant, "Sunday")
        XCTAssertTrue(saved.awaitsWalletReviewUpload)
        XCTAssertEqual(saved.reviewReason, "Проверьте покупку из уведомления Wallet")
    }
}

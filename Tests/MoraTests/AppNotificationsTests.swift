import XCTest
import Combine
import FinanceCore
@testable import Mora

@MainActor
final class AppNotificationsTests: XCTestCase {
    func testOlderSavedEventsOfferMatchingTransactionsButNeverReplaceAMissingID() {
        let now = Date()
        var ledger = Ledger.empty
        let rent = Transaction(date: now, merchant: "Rent", amount: -100, accountID: UUID())
        var event = AppNotification(date: now, message: "Transaction saved", detail: "Rent")
        ledger.transactions = [rent]
        XCTAssertEqual(event.editCandidates(in: ledger), [rent])
        event.message = "Операция сохранена"
        let previous = Transaction(date: now.addingTimeInterval(-86400), merchant: "Rent", amount: -90, accountID: rent.accountID)
        ledger.transactions = [previous, rent]
        XCTAssertEqual(event.editCandidates(in: ledger), [rent, previous])
        event.transactionID = previous.id
        XCTAssertEqual(event.editCandidates(in: ledger), [previous])
        ledger.transactions = [rent]
        XCTAssertTrue(event.editCandidates(in: ledger).isEmpty)
        event.transactionID = nil
        event.message = "Other event"
        XCTAssertTrue(event.editCandidates(in: ledger).isEmpty)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MoraNotifications-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func store(in directory: URL) async throws -> FinanceStore {
        var ledger = Ledger.empty
        ledger.preferences.automaticRates = false
        ledger.accounts = [Account(name: "Test account")]
        try LedgerFile.encode(ledger).write(to: directory.appendingPathComponent("ledger.json"))
        let store = FinanceStore(directory: directory)
        await store.load(); await store.load(); return store
    }

    private func capture(_ id: UUID = UUID(), reason: String = "Review test purchase") throws -> CloudCapture {
        let object: [String: Any] = ["id": id.uuidString, "merchant": "Test cafe", "amount": "$31.54", "currency": "",
                                   "account_id": UUID().uuidString, "date": "2026-10-18T12:00:00Z", "reason": reason, "label": "Test phone"]
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CloudCapture.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testCloudDuplicateResolvesReviewAndKeepsJournalWithoutReviewActions() async throws {
        let history = AppNotifications()
        let household = UUID(), purchase = try capture()
        history.reconcileWallet([purchase], householdID: household)
        let json: [String: Any] = ["id": purchase.id.uuidString, "event_id": UUID().uuidString,
            "transaction_id": UUID().uuidString, "merchant": purchase.merchant, "date": "2026-10-18T12:00:00Z"]
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let duplicate = try decoder.decode(CloudCaptureDuplicate.self, from: JSONSerialization.data(withJSONObject: json))
        history.reconcileDuplicates([duplicate], householdID: household)
        history.reconcileWallet([], householdID: household)
        XCTAssertEqual(history.events.count, 1)
        XCTAssertEqual(history.events[0].kind, .information)
        XCTAssertTrue(history.events[0].isResolved)
        XCTAssertTrue(history.events[0].actions.isEmpty)
        XCTAssertTrue(history.pendingWalletCaptures(householdID: household).isEmpty)
        XCTAssertEqual(history.events[0].message, L("Дубль: покупка уже есть в общей базе"))
    }

    func testWalletNotificationsNavigateToSettingsForEveryRequest() throws {
        let history = AppNotifications()
        for destination in [NotificationNavigation.Destination.inbox, .capture(UUID())] {
            history.request(destination)
            let first = try XCTUnwrap(history.navigation)
            XCTAssertEqual(first.destination.page, .settings)
            XCTAssertTrue(first.destination.showsWalletInbox)
            history.request(destination)
            XCTAssertNotEqual(history.navigation?.id, first.id, "Repeated clicks must scroll again")
        }
        history.request(.page(.imports))
        XCTAssertEqual(history.navigation?.destination.page, .imports)
        XCTAssertFalse(try XCTUnwrap(history.navigation).destination.showsWalletInbox)
        history.request(.page(.settings))
        XCTAssertFalse(try XCTUnwrap(history.navigation).destination.showsWalletInbox,
                       "Ordinary settings navigation must not scroll to Apple Pay")
    }

    func testNewWalletCardAsksForAnAccountAndShowsTheCard() throws {
        let history = AppNotifications(), household = UUID(), id = UUID(), card = UUID()
        func purchase(linked: Bool) throws -> CloudCapture {
            let object: [String: Any] = ["id": id.uuidString, "merchant": "OMNY", "amount": "", "currency": "",
                                         "account_id": UUID().uuidString, "date": "2026-10-27T12:00:00Z",
                                         "reason": linked ? "Не получена положительная сумма" : "Новая карта: выберите для неё счёт",
                                         "label": "iPhone", "card_id": card.uuidString, "card": "Chase Sapphire", "card_linked": linked]
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(CloudCapture.self, from: JSONSerialization.data(withJSONObject: object))
        }
        history.reconcileWallet([try purchase(linked: false)], householdID: household)
        XCTAssertEqual(history.events.first?.message, L("Новая карта в Wallet: выберите счет"))
        XCTAssertTrue(history.events.first?.detail?.contains("iPhone · Chase Sapphire") == true)
        XCTAssertEqual(history.events.first?.actions, [.review(id)])
        history.reconcileWallet([try purchase(linked: true)], householdID: household)
        XCTAssertEqual(history.events.count, 1)
        XCTAssertEqual(history.events.first?.message, L("Покупка из Wallet ожидает обработки"))
    }

    func testHistoryAndActionsSurviveRestartAndReadStateDoesNotRemoveEvents() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notification-history.json")
        let history = AppNotifications(fileURL: file)
        await history.load()
        let id = UUID()
        history.record("Imported", actions: [.rollbackImport(id), .imports])
        history.record("Copied")
        history.record("Copied")
        XCTAssertEqual(history.unreadCount, 3)
        await history.flush()
        let restored = AppNotifications(fileURL: file)
        await restored.load()
        XCTAssertEqual(restored.events.map(\.message), ["Copied", "Copied", "Imported"])
        XCTAssertEqual(restored.events.last?.actions, [.rollbackImport(id), .imports])
        restored.markAllRead()
        await restored.flush()
        let read = AppNotifications(fileURL: file)
        await read.load()
        XCTAssertEqual(read.events.count, 3)
        XCTAssertEqual(read.unreadCount, 0)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
    }

    func testHistoryKeepsEveryEventAndReadNoOpDoesNotPublish() async {
        let history = AppNotifications()
        for i in 0..<300 { history.record("Event \(i)") }
        XCTAssertEqual(history.events.count, 300)
        history.markAllRead()
        var updates = 0
        let observation = history.objectWillChange.sink { updates += 1 }
        history.markAllRead()
        XCTAssertEqual(updates, 0)
        withExtendedLifetime(observation) {}
    }

    func testRecentMenuKeepsOneHundredAndTheArchiveRetainsEveryPage() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notification-history.json")
        let history = AppNotifications(fileURL: file)
        for index in 0..<250 { history.record("Synthetic event \(index)") }
        history.markRecentRead()
        XCTAssertEqual(history.recentEvents.count, 100)
        XCTAssertEqual(history.unreadCount, 0)
        XCTAssertTrue(history.events.prefix(100).allSatisfy(\.isRead))
        XCTAssertTrue(history.events.dropFirst(100).allSatisfy { !$0.isRead })
        let first = await history.preparePage(), second = await history.preparePage(offset: 100)
        let last = await history.preparePage(offset: 200)
        XCTAssertEqual(first.count, 100); XCTAssertEqual(second.count, 100); XCTAssertEqual(last.count, 50)
        XCTAssertEqual(Set((first + second + last).map(\.id)).count, 250)
        await history.flush()
        let restored = AppNotifications(fileURL: file)
        await restored.load()
        XCTAssertEqual(restored.events.count, 250)
        XCTAssertEqual(restored.recentEvents.first?.message, "Synthetic event 249")
        XCTAssertEqual(restored.events.last?.message, "Synthetic event 0")
    }

    func testDamagedHistoryIsPreserved() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notification-history.json")
        let original = Data("damaged test history".utf8)
        try original.write(to: file)
        let history = AppNotifications(fileURL: file)
        await history.load()
        history.record("A new event")
        XCTAssertNotNil(history.storageError)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(history.events.count, 1)
    }

    func testWalletPollingDoesNotDuplicateEventsAndTracksResolutionAndReappearance() async throws {
        let history = AppNotifications()
        let household = UUID(), purchase = try capture()
        history.reconcileWallet([purchase], householdID: household)
        history.markAllRead()
        var updates = 0
        let observation = history.objectWillChange.sink { updates += 1 }
        history.reconcileWallet([purchase], householdID: household)
        XCTAssertEqual(updates, 0)
        history.reconcileWallet([], householdID: household)
        XCTAssertTrue(try XCTUnwrap(history.events.first).isResolved)
        history.reconcileWallet([purchase], householdID: household)
        XCTAssertEqual(history.events.count, 1)
        XCTAssertFalse(try XCTUnwrap(history.events.first).isResolved)
        XCTAssertEqual(history.unreadCount, 1)
        XCTAssertEqual(history.events.first?.actions, [.review(purchase.id)])
        withExtendedLifetime(observation) {}
    }

    func testWalletResolutionDoesNotAffectAnotherHousehold() async throws {
        let history = AppNotifications()
        let first = UUID(), second = UUID()
        history.reconcileWallet([try capture()], householdID: first)
        history.reconcileWallet([try capture()], householdID: second)
        history.reconcileWallet([], householdID: first)
        XCTAssertTrue(try XCTUnwrap(history.events.first { $0.householdID == first }).isResolved)
        XCTAssertFalse(try XCTUnwrap(history.events.first { $0.householdID == second }).isResolved)
    }

    func testPreviouslyResolvedWalletWarningDoesNotKeepUnreadBadgeAfterUpgrade() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notification-history.json"), household = UUID()
        let old = AppNotification(message: "Already corrected", kind: .review, sourceID: UUID(),
                                  householdID: household, isResolved: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([old]).write(to: file)
        let history = AppNotifications(fileURL: file)
        await history.load()
        XCTAssertEqual(history.unreadCount, 1)
        history.reconcileWallet([], householdID: household)
        XCTAssertEqual(history.unreadCount, 0)
        XCTAssertEqual(history.events.count, 1)
    }

    func testProgressUsesOneHistoryEventAndIsNotRestoredWhileRunning() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notification-history.json")
        let history = AppNotifications(fileURL: file)
        await history.load()
        let progress = history.record("Loading", progress: true)
        XCTAssertTrue(progress.isInProgress)
        await history.flush()
        let during = AppNotifications(fileURL: file)
        await during.load()
        XCTAssertTrue(during.events.isEmpty)
        let finished = history.finishProgress(progress.id, message: "Imported", actions: [.imports])
        XCTAssertEqual(finished?.id, progress.id)
        XCTAssertEqual(history.events.count, 1)
        XCTAssertFalse(try XCTUnwrap(finished).isInProgress)
        await history.flush()
        let restored = AppNotifications(fileURL: file)
        await restored.load()
        XCTAssertEqual(restored.events.map(\.message), ["Imported"])
    }

    func testAllCompletedBannersDismissAfterSevenSecondsAndKeepHistoryActions() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let regular = FinanceStore(directory: directory.appendingPathComponent("regular"))
        let transient = FinanceStore(directory: directory.appendingPathComponent("transient"))
        let progress = FinanceStore(directory: directory.appendingPathComponent("progress"))
        regular.showNotice("Save failed", kind: .error, actions: [.retryTransaction(UUID())])
        transient.showTransientNotice("Copied")
        let id = progress.beginProgressNotice("Loading")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try XCTUnwrap(progress.activeNotice).isInProgress)
        progress.finishProgressNotice(id, message: "Review purchases", kind: .warning, actions: [.inbox])
        let failure = try XCTUnwrap(regular.activeNotice)
        let completed = try XCTUnwrap(progress.activeNotice)
        try await Task.sleep(for: .seconds(6))
        XCTAssertNotNil(regular.activeNotice)
        XCTAssertNotNil(transient.activeNotice)
        XCTAssertNotNil(progress.activeNotice)
        try await expectEventually("Completed banners must dismiss after their timers finish") {
            regular.activeNotice == nil && transient.activeNotice == nil && progress.activeNotice == nil
        }
        XCTAssertEqual(regular.notifications.events, [failure])
        XCTAssertEqual(progress.notifications.events, [completed])
        XCTAssertTrue(transient.notifications.events.isEmpty)
        await regular.notifications.flush()
        await progress.notifications.flush()
    }

    func testSuccessfulProgressDismissesBannerButPreservesHistoryAndNewerNotice() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await store(in: directory)
        let first = store.beginProgressNotice("Loading")
        store.finishProgressNotice(first, message: "Imported", dismissAfter: .milliseconds(10))
        try await expectEventually("Completed progress must dismiss its banner") { store.activeNotice == nil }
        XCTAssertEqual(store.notifications.events.map(\.message), ["Imported"])
        let second = store.beginProgressNotice("Loading again")
        store.finishProgressNotice(second, message: "Imported again", dismissAfter: .milliseconds(10))
        store.showNotice("An unrelated edit")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.activeNotice?.message, "An unrelated edit")
        store.showNotice("Manually reviewed Wallet purchase", dismissAfter: .milliseconds(10))
        try await expectEventually("The reviewed purchase banner must dismiss") { store.activeNotice == nil }
        XCTAssertEqual(store.notifications.events.first?.message, "Manually reviewed Wallet purchase")
        store.showTransientNotice("Copied", dismissAfter: .milliseconds(10))
        _ = store.beginProgressNotice("Still loading")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(try XCTUnwrap(store.activeNotice).isInProgress)
    }

    func testWalletWarningUpdatesAndClearsAfterLastPurchaseIsCorrected() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await store(in: directory)
        let household = UUID(), first = try capture(), second = try capture()
        store.reconcileWallet([first, second], householdID: household)
        let id = store.beginProgressNotice("Loading", householdID: household)
        store.finishProgressNotice(id, message: "Imported", detail: "Two to review", kind: .warning,
                                   actions: [.inbox])
        store.reconcileWallet([second], householdID: household)
        XCTAssertEqual(store.activeNotice?.detail, "Покупок на проверке: 1")
        XCTAssertTrue(try XCTUnwrap(store.notifications.events.first { $0.sourceID == first.id }).isRead)
        store.reconcileWallet([], householdID: household)
        XCTAssertNil(store.activeNotice)
        XCTAssertEqual(store.notifications.unreadCount, 0)
        XCTAssertTrue(store.notifications.events.allSatisfy(\.isResolved))
    }

    func testClosingBannerKeepsHistoryAndAccountUndoSurvivesRestart() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await store(in: directory), id = try XCTUnwrap(store.ledger.accounts.first?.id)
        await store.setAccountArchived(id, archived: true)
        let action = try XCTUnwrap(store.activeNotice?.actions.first)
        store.notice = nil
        XCTAssertNil(store.activeNotice)
        XCTAssertEqual(store.notifications.events.count, 1)
        await store.notifications.flush()
        let reopened = FinanceStore(directory: directory)
        await reopened.load()
        XCTAssertTrue(reopened.canPerformNotificationAction(action))
        await reopened.performHistoryAction(action)
        XCTAssertFalse(try XCTUnwrap(reopened.ledger.account(id)).archived)
        let redo = try XCTUnwrap(reopened.activeNotice?.actions.first)
        XCTAssertTrue(reopened.canPerformNotificationAction(redo))
        await reopened.performHistoryAction(redo)
        XCTAssertTrue(try XCTUnwrap(reopened.ledger.account(id)).archived)
    }

    func testOldUndoCannotUndoANewerUnrelatedChange() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await store(in: directory), id = try XCTUnwrap(store.ledger.accounts.first?.id)
        await store.setAccountArchived(id, archived: true)
        let oldUndo = try XCTUnwrap(store.activeNotice?.actions.first)
        expectTrue(await store.update { $0.accounts[0].name = "Newer edit" })
        XCTAssertFalse(store.canPerformNotificationAction(oldUndo))
        await store.performHistoryAction(oldUndo)
        XCTAssertEqual(store.ledger.accounts[0].name, "Newer edit")
        XCTAssertTrue(store.ledger.accounts[0].archived)
        XCTAssertEqual(store.notifications.events.first?.kind, .error)
    }

    func testNoOpNotificationDoesNotOfferUndoForAnEarlierChange() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await store(in: directory)
        expectTrue(await store.update { $0.accounts[0].name = "An earlier edit" })
        XCTAssertGreaterThan(store.undoCount, 0)
        await store.applyRules()
        XCTAssertEqual(store.activeNotice?.actions, [])
    }

    func testEachImportKeepsItsOwnRollbackAction() async throws {
        let directory = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await store(in: directory)
        func importCSV(_ merchant: String) async throws {
            let table = try CSVTable.parse("date,merchant,amount,currency\n2026-10-18,\(merchant),-10,RUB\n")
            let mapping = CSVMapping(headers: table.headers, defaultAccountID: store.ledger.accounts[0].id)
            expectTrue(await store.importCSV(table, mapping: mapping, filename: "test.csv", expected: store.ledger))
        }
        try await importCSV("First")
        let firstAction = try XCTUnwrap(store.activeNotice?.actions.first)
        guard case .rollbackImport(let firstID) = firstAction else { return XCTFail("Missing import action") }
        try await importCSV("Second")
        XCTAssertTrue(store.canPerformNotificationAction(firstAction))
        await store.rollbackImport(firstID)
        XCTAssertEqual(store.ledger.transactions.map(\.merchant), ["Second"])
        XCTAssertFalse(store.canPerformNotificationAction(firstAction))
        XCTAssertEqual(store.notifications.events.count, 3)
    }
}

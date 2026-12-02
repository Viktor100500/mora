import XCTest
import os
import Combine
import AppKit
import SwiftUI
@testable import FinanceCore
@testable import Mora

private final class SyncStubProtocol: URLProtocol {
    // Test callbacks are installed before requests and executed under this lock.
    private static let handlers = OSAllocatedUnfairLock<((URLRequest) throws -> (Int, Data))?>(uncheckedState: nil)
    static var handler: ((URLRequest) throws -> (Int, Data))? {
        get { handlers.withLockUnchecked { $0 } }
        set { handlers.withLockUnchecked { $0 = newValue } }
    }
    static func requestBody(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: 1024)
            if count < 0 { throw stream.streamError ?? CloudAPIError.invalidResponse }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let request = request
        do {
            // Existing sync scenarios have no duplicate captures.
            let (status, data) = request.url!.lastPathComponent == "mora_list_capture_duplicates"
                ? (200, Data("[]".utf8)) : try Self.handlers.withLockUnchecked { try $0!(request) }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private func walletImportResponse(_ remote: inout Ledger, version: inout Int, householdID: UUID) throws -> Data {
    let ids = Set(remote.transactions.filter { $0.importBatchID == nil }.map(\.id))
    let batch = try remote.recordImport(addedIDs: ids, filename: "Покупки из Apple Shortcuts", source: "Apple Shortcuts", totalRows: ids.count)
    if batch != nil { version += 1 }
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let snapshot = String(decoding: try encoder.encode(remote), as: UTF8.self)
    let batchJSON = batch.map { "\"\($0.id)\"" } ?? "null"
    return Data("{\"batch_id\":\(batchJSON),\"envelope\":{\"household_id\":\"\(householdID)\",\"name\":\"Test\",\"version\":\(version),\"snapshot\":\(snapshot)}}".utf8)
}

@MainActor
final class CloudSyncTests: XCTestCase {
    private var directory: URL!
    private var store: FinanceStore!
    private var cloud: CloudSync!
    private let householdID = UUID()

    func testPairingPromptRendersForConnectedHouseholdWithoutAmbientStore() async throws {
        defer { try? cleanup() }
        try await prepare()
        XCTAssertTrue(cloud.signedIn)
        XCTAssertNotNil(cloud.householdID)
        XCTAssertFalse(store.isDemo)
        _ = NSApplication.shared
        let pairing = PairingServer()
        defer { pairing.update(active: false, cloud: cloud) }
        // The prompt sits outside ContentView's environment modifiers at launch.
        // A connected household must render even without an ambient FinanceStore.
        let host = NSHostingView(rootView: Text("Connected Mora")
            .modifier(PairingPrompt(pairing: pairing, cloud: cloud, store: store)))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
    }

    func testReviewScrollWaitsForTheSettingsDocumentToGrow() async throws {
        _ = NSApplication.shared
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let document = FlippedReviewDocument(frame: NSRect(x: 0, y: 0, width: 800, height: 800))
        let section = SectionScrollAnchor.AnchorView(frame: NSRect(x: 0, y: 1500, width: 800, height: 300))
        document.addSubview(section)
        scroll.documentView = document
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scroll
        defer { window.contentView = nil }
        let request = UUID()
        var completed: UUID?
        section.onScroll = { completed = $0 }
        section.request = request
        section.scheduleScroll()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(completed, "Do not consume the request against the previous page's height")
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        document.setFrameSize(NSSize(width: 800, height: 2200))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(completed, request)
        XCTAssertLessThanOrEqual(scroll.documentVisibleRect.minY, section.frame.minY)
        XCTAssertGreaterThanOrEqual(scroll.documentVisibleRect.maxY, section.frame.maxY)
    }

    func testWalletReviewNotificationsScrollMainSettingsAndRepeatFromTransactions() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.preferences.automaticRates = false
        ledger.preferences.baseCurrency = "USD"
        ledger.accounts = ["USD", "EUR", "RUB", "RSD"].map { Account(name: "Review \($0)", currency: $0) }
        ledger.preferences.rates = ["USD": 1, "EUR": Decimal(string: "1.1")!, "RUB": Decimal(string: "0.012")!, "RSD": Decimal(string: "0.0095")!]
        try await prepare(ledger: ledger)
        let purchaseID = UUID()
        let captures = """
        [{"id":"\(purchaseID)","merchant":"Review cafe","amount":"","currency":"USD",
          "account_id":"\(ledger.accounts[0].id)","date":"2026-11-09T12:00:00Z",
          "reason":"Не получена положительная сумма","label":"Test iPhone"}]
        """
        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_list_pending" ? captures : "[]").utf8))
        }
        await cloud.refreshLists()
        XCTAssertEqual(cloud.pending.count, 1)
        _ = NSApplication.shared
        let navigation = WalletSettingsNavigationState()
        let host = NSHostingView(rootView: WalletSettingsNavigationHarness(navigation: navigation,
            store: store, cloud: cloud))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        try await Task.sleep(for: .seconds(1))
        host.layoutSubtreeIfNeeded()

        func sectionAnchor(_ view: NSView) -> SectionScrollAnchor.AnchorView? {
            if let anchor = view as? SectionScrollAnchor.AnchorView { return anchor }
            return view.subviews.lazy.compactMap(sectionAnchor).first
        }
        for size in [NSSize(width: 1180, height: 900), NSSize(width: 1728, height: 1008), NSSize(width: 1040, height: 700)] {
            window.setContentSize(size)
            for destination in [NotificationNavigation.Destination.inbox, .inbox, .capture(purchaseID)] {
                if case .capture = destination { navigation.page = .transactions }
                else { navigation.page = .overview }
                try await Task.sleep(for: .milliseconds(300))
                host.layoutSubtreeIfNeeded()
                store.notifications.request(destination)
                try await expectEventually("Apple Pay must finish scrolling at \(size), from \(destination)") {
                    host.layoutSubtreeIfNeeded()
                    guard navigation.page == .settings, let anchor = sectionAnchor(host),
                          anchor.request == nil, let scroll = anchor.enclosingScrollView,
                          let document = scroll.documentView else { return false }
                    let section = anchor.convert(anchor.bounds, to: document)
                    let visible = scroll.documentVisibleRect
                    return visible.minY > 500 && section.minY >= visible.minY - 1
                        && section.minY + min(section.height, 200) <= visible.maxY + 1
                }
                XCTAssertEqual(navigation.page, .settings)
                let anchor = try XCTUnwrap(sectionAnchor(host))
                let scroll = try XCTUnwrap(anchor.enclosingScrollView)
                let document = try XCTUnwrap(scroll.documentView)
                let section = anchor.convert(anchor.bounds, to: document)
                let visible = scroll.documentVisibleRect
                // An arbitrary offset > 500 can still leave Apple Pay off-screen.
                // Its heading and the first purchase must actually be in view.
                XCTAssertGreaterThan(visible.minY, 500)
                XCTAssertGreaterThanOrEqual(section.minY, visible.minY - 1)
                XCTAssertLessThanOrEqual(section.minY + min(section.height, 200), visible.maxY + 1,
                                         "Apple Pay must be visible at \(size), from \(destination)")
                XCTAssertTrue(window.sheets.isEmpty)

                // Repeating the action while Settings is already open must scroll again.
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                store.notifications.request(destination)
                try await expectEventually("Repeating the action must finish scrolling to Apple Pay") {
                    host.layoutSubtreeIfNeeded()
                    return anchor.request == nil && scroll.documentVisibleRect.minY > 500
                        && anchor.convert(anchor.bounds, to: document).minY + 100
                            <= scroll.documentVisibleRect.maxY + 1
                }
                XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 500)
                XCTAssertLessThanOrEqual(anchor.convert(anchor.bounds, to: document).minY + 100,
                                         scroll.documentVisibleRect.maxY + 1)
            }
        }
        if let path = ProcessInfo.processInfo.environment["MORA_WALLET_SETTINGS_SNAPSHOT"],
           let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        await store.notifications.flush()
    }

    func testConnectionOutageIsReportedOnceAndRecoveryOnce() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { _ in throw URLError(.networkConnectionLost) }
        await cloud.synchronize(inBackground: true)
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(store.notifications.events.filter { $0.connectionState == .lost }.count, 1)
        XCTAssertEqual(store.notifications.events.count, 1)
        await cloud.pause(false)
        XCTAssertEqual(store.notifications.events.count, 1)
        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":0}" : "[]").utf8))
        }
        await cloud.synchronize(inBackground: true)
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(store.notifications.events.filter { $0.connectionState == .restored }.count, 1)
        XCTAssertEqual(store.notifications.events.count, 2)
        SyncStubProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(store.notifications.events.filter { $0.connectionState == .lost }.count, 2)
    }

    private func prepare(ledger: Ledger = .empty,
        walletRate: @escaping @MainActor @Sendable (Decimal, String, String, Date) async throws -> CardConversion = {
            _, _, _, _ in throw LedgerError.invalid("Test rate unavailable")
        }) async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MoraSyncTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try LedgerFile.encode(ledger).write(to: directory.appendingPathComponent("ledger.json"))
        store = FinanceStore(directory: directory)
        await store.load()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncStubProtocol.self]
        let sessionData = OSAllocatedUnfairLock<Data?>(initialState: nil)
        cloud = CloudSync(store: store, transport: URLSession(configuration: config), walletRate: walletRate,
            sessionReader: { _ in sessionData.withLock { $0 } },
            sessionWriter: { data, _ in sessionData.withLock { $0 = data } })
        let snapshot = String(decoding: try LedgerFile.encode(CloudMerge.shared(store.ledger)), as: UTF8.self)
        let envelope = "{\"household_id\":\"\(householdID)\",\"name\":\"Test\",\"version\":1,\"snapshot\":\(snapshot)}"
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "token":
                return (200, Data("{\"access_token\":\"test-access\",\"refresh_token\":\"test-refresh\",\"expires_at\":4102444800,\"user\":{\"id\":\"\(UUID())\"}}".utf8))
            case "mora_create_household": return (200, Data(envelope.utf8))
            default: return (200, Data("[]".utf8))
            }
        }
        await cloud.signIn(url: "https://test-mora.supabase.co", key: "sb_publishable_test", email: "test@example.test", password: "test")
        await cloud.createHousehold(name: "Test")
        XCTAssertNil(cloud.error)
        XCTAssertTrue(cloud.enabled)
    }

    private func cleanup() throws {
        SyncStubProtocol.handler = nil
        cloud = nil
        store = nil
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testLocalInterfaceIsVisibleAndEditableWhileFirstCloudRequestIsBlocked() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.preferences.automaticRates = false
        ledger.accounts = [Account(name: "Local account", currency: "USD")]
        ledger.transactions = [FinanceCore.Transaction(date: Date(), merchant: "Already saved", amount: -3, accountID: ledger.accounts[0].id)]
        try await prepare(ledger: ledger)
        let requested = expectation(description: "First cloud request after local reveal")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var first = true
        SyncStubProtocol.handler = { request in
            if first {
                first = false
                requested.fulfill()
                guard release.wait(timeout: .now() + 10) == .success else { throw URLError(.timedOut) }
            }
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200, Data("{\"version\":1,\"pending_count\":0}".utf8))
            case "mora_save_household": return (200, Data("false".utf8))
            default: return (200, Data("[]".utf8))
            }
        }
        _ = NSApplication.shared
        let suite = "MoraBlockedLaunch-\(UUID())"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(false, forKey: "mora.merchantCategories.online")
        let categorizer = MerchantCategorizer(preferences: preferences, lookup: { _ in nil })
        let host = NSHostingView(rootView: ContentView(page: .constant(.overview), sheet: .constant(nil))
            .environmentObject(store).environmentObject(cloud).environmentObject(categorizer))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1320, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await fulfillment(of: [requested], timeout: 7)
        func hasSplash(_ view: NSView) -> Bool { view is LaunchParticleView || view.subviews.contains(where: hasSplash) }
        XCTAssertFalse(hasSplash(host), "A blocked cloud request must start after the local interface is revealed")
        XCTAssertFalse(store.isLoading)
        XCTAssertFalse(store.isDeferringUpdates)
        XCTAssertEqual(store.ledger.transactions.count, 1)
        await store.update { $0.accounts[0].name = "Edited while offline" }
        XCTAssertEqual(store.ledger.accounts[0].name, "Edited while offline")
        release.signal()
        window.contentView = nil
        await cloud.finishPendingWrites()
        await categorizer.finishPendingWrites()
        await store.notifications.flush()
    }

    func testStartupShowsWalletProgressBeforeFirstServerResponseAndClearsEmptyResult() async throws {
        defer { try? cleanup() }
        try await prepare()
        let requested = expectation(description: "First startup request")
        let response = DispatchSemaphore(value: 0)
        var first = true
        SyncStubProtocol.handler = { request in
            if first {
                first = false
                requested.fulfill()
                guard response.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            }
            return (200, Data((request.url!.lastPathComponent == "mora_get_status"
                ? "{\"version\":1,\"pending_count\":0}" : "[]").utf8))
        }
        let syncing = Task { await cloud.synchronize(inBackground: true, showWalletProgress: true) }
        await fulfillment(of: [requested], timeout: 2)
        XCTAssertEqual(store.activeNotice?.isInProgress, true)
        XCTAssertEqual(store.activeNotice?.message, "Загружаем покупки из Wallet…")
        XCTAssertTrue(store.ledger.transactions.isEmpty)
        response.signal()
        await syncing.value
        XCTAssertNil(cloud.error)
        XCTAssertNil(store.activeNotice)
        XCTAssertFalse(store.notifications.events.contains { $0.isInProgress })

        var notices: [AppNotification] = []
        let observation = store.$activeNotice.compactMap { $0 }.sink { notices.append($0) }
        await cloud.synchronize(inBackground: true)
        XCTAssertTrue(notices.isEmpty, "Ordinary empty polls stay quiet")
        withExtendedLifetime(observation) {}
    }

    func testStartupRemindsAboutSeenReviewsForThreeSecondsAndOrdinaryPollsStayQuiet() async throws {
        defer { try? cleanup() }
        try await prepare()
        let capture = CloudCapture(id: UUID(), merchant: "Test cafe", amount: "", account_id: UUID(), date: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        var remaining = [capture]
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200, Data("{\"version\":1,\"pending_count\":\(remaining.count)}".utf8))
            case "mora_list_pending": return (200, try encoder.encode(remaining))
            default: return (200, Data("[]".utf8))
            }
        }
        await cloud.refreshLists()
        store.notifications.markAllRead()
        await cloud.synchronize(inBackground: true, showWalletProgress: true)
        let reminder = try XCTUnwrap(store.activeNotice)
        XCTAssertEqual(reminder.message, "Покупки ждут проверки")
        XCTAssertEqual(reminder.detail, "Покупок на проверке: 1")
        XCTAssertEqual(reminder.kind, .warning)
        XCTAssertEqual(reminder.actions, [.inbox])
        XCTAssertFalse(reminder.isInProgress)
        try await Task.sleep(for: .milliseconds(2_600))
        XCTAssertEqual(store.activeNotice?.id, reminder.id)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(store.activeNotice)
        XCTAssertTrue(store.notifications.events.contains { $0.actions == [.review(capture.id)] })
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(store.activeNotice, "Known reviews must not produce reminders every eight-second poll")
        await cloud.synchronize(inBackground: true, showWalletProgress: true)
        XCTAssertEqual(store.activeNotice?.message, "Покупки ждут проверки", "Each startup reminds again even for read reviews")
        remaining = []
        await cloud.synchronize(inBackground: true, showWalletProgress: true)
        XCTAssertNil(store.activeNotice)
        XCTAssertTrue(cloud.pending.isEmpty)
        XCTAssertTrue(store.notifications.pendingWalletCaptures(householdID: householdID).isEmpty)
    }

    func testOfflineRestartRestoresReadReviewsAndShowsTheStartupReminder() async throws {
        defer { try? cleanup() }
        try await prepare()
        let capture = CloudCapture(id: UUID(), merchant: "Test cafe", amount: "", account_id: UUID(), date: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        SyncStubProtocol.handler = { request in
            (200, try request.url!.lastPathComponent == "mora_list_pending" ? encoder.encode([capture]) : Data("[]".utf8))
        }
        await cloud.refreshLists()
        store.notifications.markAllRead()
        await store.notifications.flush()
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("cloud-settings.json"))) as! [String: Any]
        let userID = try XCTUnwrap(settings["userID"] as? String)
        let savedSession = Data("{\"access_token\":\"test-access\",\"refresh_token\":\"test-refresh\",\"expires_at\":4102444800,\"user\":{\"id\":\"\(userID)\"}}".utf8)
        let reopenedStore = FinanceStore(directory: directory)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SyncStubProtocol.self]
        let reopenedCloud = CloudSync(store: reopenedStore, transport: URLSession(configuration: config),
            sessionReader: { _ in savedSession }, sessionWriter: { _, _ in })
        await reopenedCloud.prepare(store: reopenedStore)
        XCTAssertNil(reopenedCloud.error)
        XCTAssertEqual(reopenedCloud.pending.map(\.id), [capture.id])
        XCTAssertEqual(reopenedStore.notifications.unreadCount, 0)
        SyncStubProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        await reopenedCloud.synchronize(inBackground: true, showWalletProgress: true)
        XCTAssertEqual(reopenedCloud.pending.map(\.id), [capture.id])
        XCTAssertEqual(reopenedStore.activeNotice?.message, "Покупки ждут проверки")
        XCTAssertEqual(reopenedStore.activeNotice?.kind, .warning)
        XCTAssertEqual(reopenedStore.activeNotice?.actions, [.inbox])
        await reopenedCloud.finishPendingWrites()
        await reopenedStore.notifications.flush()
    }

    func testPausedStartupDoesNotShowWalletProgressOrContactServer() async throws {
        defer { try? cleanup() }
        try await prepare()
        await cloud.pause(true)
        SyncStubProtocol.handler = { _ in
            XCTFail("Paused cloud sync must not contact the server")
            throw URLError(.badURL)
        }
        await cloud.synchronize(inBackground: true, showWalletProgress: true)
        XCTAssertNil(store.activeNotice)
    }

    func testAutomaticForeignWalletBookingRetriesWithoutPartialWritesOrDuplicates() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "EUR test", currency: "EUR", conversionFeePercent: Decimal(string: "0.23"))]
        var quoteCalls = 0
        try await prepare(ledger: ledger, walletRate: { amount, from, to, date in
            quoteCalls += 1
            return CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to, rate: Decimal(string: "0.9")!, date: date)
        })
        let id = UUID(), account = ledger.accounts[0].id
        let captures = "[{\"id\":\"\(id)\",\"merchant\":\"Test store\",\"amount\":\"$14.70\",\"currency\":\"\",\"account_id\":\"\(account)\",\"date\":\"2026-10-19T20:00:00Z\",\"label\":\"Test phone\"}]"
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        struct Request: Decodable { let p_capture_id: UUID; let p_transaction: FinanceCore.Transaction }
        var remote = CloudMerge.shared(store.ledger), attempts = 0, recorded = false, version = 1
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status":
                return (200, Data("{\"version\":\(version),\"pending_count\":\(recorded ? 0 : 1)}".utf8))
            case "mora_collect_wallet_import":
                return (200, try walletImportResponse(&remote, version: &version, householdID: self.householdID))
            case "mora_review_capture":
                attempts += 1
                let body = try decoder.decode(Request.self, from: SyncStubProtocol.requestBody(request))
                XCTAssertEqual(body.p_capture_id, id); XCTAssertEqual(body.p_transaction.id, id)
                XCTAssertEqual(body.p_transaction.amount, Decimal(string: "-13.26"))
                XCTAssertEqual(body.p_transaction.conversion?.feePercent, Decimal(string: "0.23"))
                if attempts == 1 { return (503, Data("{\"message\":\"Test unavailable\"}".utf8)) }
                recorded = true; version = 2; remote.transactions = [body.p_transaction]
                let snapshot = String(decoding: try encoder.encode(remote), as: UTF8.self)
                return (200, Data("{\"household_id\":\"\(self.householdID)\",\"name\":\"Test\",\"version\":2,\"snapshot\":\(snapshot)}".utf8))
            default: return (200, Data((recorded ? "[]" : captures).utf8))
            }
        }
        await cloud.synchronize(inBackground: true)
        XCTAssertTrue(store.ledger.transactions.isEmpty)
        XCTAssertEqual(cloud.pending.count, 1); XCTAssertNotNil(cloud.error)
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(store.ledger.transactions.count, 1); XCTAssertTrue(cloud.pending.isEmpty)
        XCTAssertEqual(store.ledger.transactions.first?.externalID, "wallet:" + id.uuidString.lowercased())
        XCTAssertNil(cloud.error)
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(attempts, 2); XCTAssertEqual(quoteCalls, 2)
        XCTAssertEqual(store.ledger.transactions.count, 1)
    }

    func testRejectedCaptureDoesNotRetryOrPreventOtherLocalChangesFromSyncing() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "EUR test", currency: "EUR")]
        try await prepare(ledger: ledger, walletRate: { amount, from, to, date in
            CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to, rate: 1, date: date)
        })
        let capture = CloudCapture(id: UUID(), merchant: "Needs review", amount: "3", currency: "USD", account_id: ledger.accounts[0].id, date: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var remote = CloudMerge.shared(store.ledger), version = 1, bookingRequests = 0, savedEdits = 0
        func envelope() throws -> Data {
            let snapshot = String(decoding: try encoder.encode(remote), as: UTF8.self)
            return Data("{\"household_id\":\"\(householdID)\",\"name\":\"Test\",\"version\":\(version),\"snapshot\":\(snapshot)}".utf8)
        }
        struct Save: Decodable { let p_snapshot: Ledger }
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200, Data("{\"version\":\(version),\"pending_count\":1}".utf8))
            case "mora_get_household": return (200, try envelope())
            case "mora_save_household":
                remote = try decoder.decode(Save.self, from: SyncStubProtocol.requestBody(request)).p_snapshot
                version += 1; savedEdits += 1
                return (200, Data("true".utf8))
            case "mora_review_capture":
                bookingRequests += 1
                return (400, Data("{\"message\":\"Converted amount differs\"}".utf8))
            default: return (200, try encoder.encode([capture]))
            }
        }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error, "A rejected purchase must not fail the whole household sync")
        XCTAssertEqual(cloud.pending.map(\.id), [capture.id])
        await store.update { $0.accounts[0].name = "Independent edit" }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error)
        XCTAssertEqual(bookingRequests, 1, "Unchanged invalid captures wait for review")
        XCTAssertEqual(savedEdits, 1)
        XCTAssertEqual(remote.accounts[0].name, "Independent edit")
        XCTAssertTrue(store.ledger.transactions.isEmpty)
    }

    func testUnchangedBackgroundPollsPublishNothing() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":0}" : "[]").utf8))
        }
        var updates = 0
        let subscription = cloud.objectWillChange.sink { updates += 1 }
        let lastSync = cloud.lastSync
        for _ in 0..<3 { await cloud.synchronize(inBackground: true) }
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(cloud.lastSync, lastSync)
        XCTAssertFalse(cloud.busy)
        withExtendedLifetime(subscription) {}
    }

    func testCaptureReplacementWithSameCountRefreshesOnce() async throws {
        defer { try? cleanup() }
        try await prepare()
        func capture(_ id: UUID, reason: String) -> String {
            "[{\"id\":\"\(id)\",\"merchant\":\"Test cafe\",\"amount\":\"$31.54\",\"currency\":\"\",\"account_id\":\"\(UUID())\",\"date\":\"2026-10-18T12:00:00Z\",\"reason\":\"\(reason)\",\"label\":\"Test phone\"}]"
        }
        var response = capture(UUID(), reason: "Не получена положительная сумма")
        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":1}" : response).utf8))
        }
        await cloud.synchronize(inBackground: true)
        let oldID = cloud.pending.first?.id
        XCTAssertEqual(store.notifications.events.filter { $0.kind == .review }.count, 1)
        response = capture(UUID(), reason: "Не получена валюта покупки")
        await cloud.synchronize(inBackground: true)
        XCTAssertNotEqual(cloud.pending.first?.id, oldID)
        XCTAssertEqual(cloud.pending.first?.reason, "Не получена валюта покупки")
        XCTAssertEqual(store.notifications.events.filter { $0.kind == .review }.count, 2)
        XCTAssertTrue(try XCTUnwrap(store.notifications.events.first { $0.sourceID == oldID }).isResolved)
        var updates = 0
        let subscription = cloud.objectWillChange.sink { updates += 1 }
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(updates, 0)
        withExtendedLifetime(subscription) {}
    }

    func testNewRemoteVersionWithIdenticalDataPublishesNothing() async throws {
        defer { try? cleanup() }
        try await prepare()
        let snapshot = String(decoding: try LedgerFile.encode(CloudMerge.shared(store.ledger)), as: UTF8.self)
        let envelope = "{\"household_id\":\"\(householdID)\",\"name\":\"Test\",\"version\":2,\"snapshot\":\(snapshot)}"
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200, Data("{\"version\":2,\"pending_count\":0}".utf8))
            case "mora_get_household": return (200, Data(envelope.utf8))
            default: return (200, Data("[]".utf8))
            }
        }
        var updates = 0
        let subscription = cloud.objectWillChange.sink { updates += 1 }
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(updates, 0)
        XCTAssertNil(cloud.error)
        withExtendedLifetime(subscription) {}
    }

    func testDismissCaptureUsesItsOwnIDAndNeedsNoAmountOrNewAccount() async throws {
        defer { try? cleanup() }
        try await prepare()
        let captureID = UUID(), accountID = UUID()
        let captureJSON = "[{\"id\":\"\(captureID)\",\"merchant\":\"\",\"amount\":\"\",\"currency\":\"\",\"account_id\":\"\(accountID)\",\"date\":\"2026-10-18T12:00:00Z\",\"reason\":\"Missing amount\",\"label\":\"Test phone\"}]"
        var dismissed = false
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200, Data("{\"version\":1,\"pending_count\":\(dismissed ? 0 : 1)}".utf8))
            case "mora_resolve_capture":
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: SyncStubProtocol.requestBody(request)) as? [String: Any])
                XCTAssertEqual((body["p_capture_id"] as? String)?.lowercased(), captureID.uuidString.lowercased())
                XCTAssertEqual((body["p_account_id"] as? String)?.lowercased(), accountID.uuidString.lowercased())
                XCTAssertEqual(body["p_amount"] as? String, "")
                XCTAssertEqual(body["p_dismiss"] as? Bool, true)
                dismissed = true
                return (200, Data("true".utf8))
            default: return (200, Data((dismissed ? "[]" : captureJSON).utf8))
            }
        }
        await cloud.synchronize(inBackground: true)
        let capture = try XCTUnwrap(cloud.pending.first)
        let ledger = store.ledger
        await cloud.resolve(capture, account: capture.account_id, amount: "", merchant: capture.merchant, dismiss: true)
        XCTAssertTrue(dismissed)
        XCTAssertTrue(cloud.pending.isEmpty)
        XCTAssertEqual(store.ledger, ledger)
        XCTAssertTrue(try XCTUnwrap(store.notifications.events.first { $0.sourceID == captureID }).isResolved)
        XCTAssertNil(cloud.error)
    }

    func testRepeatedBackgroundErrorsDoNotFlashAndRecoveryPublishesOnce() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { _ in (503, Data("{\"message\":\"Test offline\"}".utf8)) }
        await cloud.synchronize(inBackground: true)
        XCTAssertNotNil(cloud.error)
        var updates = 0
        let subscription = cloud.objectWillChange.sink { updates += 1 }
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(updates, 0)
        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":0}" : "[]").utf8))
        }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error)
        XCTAssertEqual(updates, 1)
        withExtendedLifetime(subscription) {}
    }

    func testUserActionWaitsForBackgroundRequestInsteadOfDisappearing() async throws {
        defer { try? cleanup() }
        try await prepare()
        let started = expectation(description: "Background request started")
        started.assertForOverFulfill = false // A completed batch verifies status again.
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status":
                started.fulfill()
                Thread.sleep(forTimeInterval: 0.15)
                return (200, Data("{\"version\":1,\"pending_count\":0}".utf8))
            case "mora_create_invitation": return (200, Data("\"test-invitation\"".utf8))
            default: return (200, Data("[]".utf8))
            }
        }
        let polling = Task { await cloud.synchronize(inBackground: true) }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertFalse(cloud.busy)
        await cloud.invite()
        await polling.value
        XCTAssertEqual(cloud.invitation, "test-invitation")
        XCTAssertFalse(cloud.busy)
        XCTAssertNil(cloud.error)
    }

    func testBatchPublishesConfirmedPurchasesWhileConversionAndLocalEditsContinue() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "EUR test", currency: "EUR")]
        let first = UUID(), second = UUID(), late = UUID(), incomplete = UUID()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        func capture(_ id: UUID, amount: String = "$10") throws -> CloudCapture {
            let data = try JSONSerialization.data(withJSONObject: ["id": id.uuidString,
                "merchant": "Test shop", "amount": amount, "currency": "USD",
                "account_id": ledger.accounts[0].id.uuidString, "date": "2026-10-23T12:00:00Z", "label": "Test phone"])
            return try decoder.decode(CloudCapture.self, from: data)
        }
        var remaining = try [capture(first), capture(second), capture(incomplete, amount: "")]
        var quoteCalls = 0
        try await prepare(ledger: ledger, walletRate: { amount, from, to, date in
            quoteCalls += 1
            XCTAssertEqual(self.store.activeNotice?.isInProgress, true)
            XCTAssertFalse(self.store.isDeferringUpdates)
            XCTAssertEqual(self.store.ledger.transactions.count, quoteCalls - 1)
            XCTAssertTrue(self.cloud.pending.isEmpty)
            XCTAssertFalse(self.store.notifications.events.contains { $0.kind == .review })
            if quoteCalls == 2 {
                // Simulate the two-second disk watcher seeing the first durable write.
                XCTAssertEqual(try LedgerFile.decode(Data(contentsOf: self.store.fileURL)).transactions.count, 1)
                await self.store.reloadFromDisk()
                XCTAssertEqual(self.store.ledger.transactions.count, 1)
                // User edits must become visible before the remaining quotes finish.
                await self.store.update { $0.accounts[0].name = "Edited during quote" }
                XCTAssertEqual(self.store.ledger.accounts[0].name, "Edited during quote")
                remaining.append(try capture(late))
            }
            return CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to, rate: 1, date: date)
        })
        var remote = CloudMerge.shared(store.ledger), version = 1
        func envelope() throws -> Data {
            let snapshot = String(decoding: try encoder.encode(remote), as: UTF8.self)
            return Data("{\"household_id\":\"\(householdID)\",\"name\":\"Test\",\"version\":\(version),\"snapshot\":\(snapshot)}".utf8)
        }
        struct Review: Decodable { let p_capture_id: UUID; let p_transaction: FinanceCore.Transaction }
        struct Save: Decodable { let p_snapshot: Ledger }
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200, Data("{\"version\":\(version),\"pending_count\":\(remaining.count)}".utf8))
            case "mora_get_household": return (200, try envelope())
            case "mora_save_household":
                remote = try decoder.decode(Save.self, from: SyncStubProtocol.requestBody(request)).p_snapshot
                version += 1
                return (200, Data("true".utf8))
            case "mora_review_capture":
                let body = try decoder.decode(Review.self, from: SyncStubProtocol.requestBody(request))
                remote.transactions.append(body.p_transaction)
                let reviewedID = body.p_capture_id
                remaining.removeAll { @Sendable in $0.id == reviewedID }
                version += 1
                return (200, try envelope())
            case "mora_collect_wallet_import":
                return (200, try walletImportResponse(&remote, version: &version, householdID: self.householdID))
            default: return (200, try encoder.encode(remaining))
            }
        }
        var visibleCounts: [Int] = [], pendingCounts: [Int] = []
        cloud.preparePresentation = { store in
            XCTAssertFalse(store.ledger.transactions.isEmpty)
            XCTAssertFalse(store.isDeferringUpdates)
            await store.update { ledger in
                ledger.accounts[0].name = "Edited during sync"
                let categoryID = ledger.categories.first { $0.name == "Покупки" }!.id
                for index in ledger.transactions.indices { ledger.transactions[index].categoryID = categoryID }
            }
        }
        let ledgerObservation = store.$ledger.dropFirst().sink { visibleCounts.append($0.transactions.count) }
        let pendingObservation = cloud.$pending.dropFirst().sink { pendingCounts.append($0.count) }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error)
        XCTAssertEqual(quoteCalls, 3)
        XCTAssertTrue(visibleCounts.contains(1))
        XCTAssertTrue(visibleCounts.contains(2))
        XCTAssertEqual(visibleCounts.last, 3)
        XCTAssertEqual(store.ledger.accounts[0].name, "Edited during sync")
        XCTAssertTrue(store.ledger.transactions.allSatisfy { $0.categoryID != nil })
        XCTAssertEqual(pendingCounts, [1])
        XCTAssertEqual(cloud.pending.map(\.id), [incomplete])
        XCTAssertEqual(store.notifications.events.filter { $0.kind == .review }.map(\.sourceID), [incomplete])
        XCTAssertEqual(store.activeNotice?.message, "Покупки ждут проверки")
        XCTAssertEqual(store.activeNotice?.kind, .warning)
        XCTAssertFalse(store.isDeferringUpdates)
        XCTAssertFalse(store.activeNotice?.isInProgress == true)
        withExtendedLifetime((ledgerObservation, pendingObservation)) {}
    }

    /// The background categorizer writes while Wallet booking waits for a quote. The
    /// server's reply does not contain that unsent edit yet, so merging against a fresh
    /// disk read would treat the server's old empty category as newer and erase it.
    func testCategoryAssignedDuringWalletBookingSurvivesTheServerReply() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "EUR test", currency: "EUR")]
        let first = UUID(), second = UUID()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        func capture(_ id: UUID, merchant: String) throws -> CloudCapture {
            let data = try JSONSerialization.data(withJSONObject: ["id": id.uuidString,
                "merchant": merchant, "amount": "$10", "currency": "USD",
                "account_id": ledger.accounts[0].id.uuidString, "date": "2026-10-23T12:00:00Z", "label": "Test phone"])
            return try decoder.decode(CloudCapture.self, from: data)
        }
        var remaining = try [capture(first, merchant: "Test bistro"), capture(second, merchant: "Test shop")]
        let dining = ledger.categories.first { $0.name == "Кафе и рестораны" }!.id
        var quoteCalls = 0
        try await prepare(ledger: ledger, walletRate: { amount, from, to, date in
            quoteCalls += 1
            if quoteCalls == 2 {
                // The categorizer assigns the first, already booked purchase.
                await self.store.update { ledger in
                    let index = ledger.transactions.firstIndex { $0.merchant == "Test bistro" }!
                    ledger.transactions[index].categoryID = dining
                }
            }
            return CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to, rate: 1, date: date)
        })
        var remote = CloudMerge.shared(store.ledger), version = 1
        func envelope() throws -> Data {
            let snapshot = String(decoding: try encoder.encode(remote), as: UTF8.self)
            return Data("{\"household_id\":\"\(householdID)\",\"name\":\"Test\",\"version\":\(version),\"snapshot\":\(snapshot)}".utf8)
        }
        struct Review: Decodable { let p_capture_id: UUID; let p_transaction: FinanceCore.Transaction }
        struct Save: Decodable { let p_snapshot: Ledger }
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200, Data("{\"version\":\(version),\"pending_count\":\(remaining.count)}".utf8))
            case "mora_get_household": return (200, try envelope())
            case "mora_save_household":
                remote = try decoder.decode(Save.self, from: SyncStubProtocol.requestBody(request)).p_snapshot
                version += 1
                return (200, Data("true".utf8))
            case "mora_review_capture":
                let body = try decoder.decode(Review.self, from: SyncStubProtocol.requestBody(request))
                remote.transactions.append(body.p_transaction)
                let reviewedID = body.p_capture_id
                remaining.removeAll { @Sendable in $0.id == reviewedID }
                version += 1
                return (200, try envelope())
            case "mora_collect_wallet_import":
                return (200, try walletImportResponse(&remote, version: &version, householdID: self.householdID))
            default: return (200, try encoder.encode(remaining))
            }
        }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error)
        XCTAssertEqual(quoteCalls, 2)
        XCTAssertEqual(store.ledger.transactions.count, 2)
        XCTAssertEqual(store.ledger.transactions.first { $0.merchant == "Test bistro" }?.categoryID, dining)
        // The next synchronization uploads the preserved category.
        await cloud.synchronize(inBackground: true)
        XCTAssertEqual(remote.transactions.first { $0.merchant == "Test bistro" }?.categoryID, dining)
    }

    func testFailedBatchReleasesPresentationAndDoesNotReportSuccess() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { _ in (503, Data("{\"message\":\"Test offline\"}".utf8)) }
        await cloud.synchronize(inBackground: true)
        XCTAssertFalse(store.isDeferringUpdates)
        XCTAssertFalse(store.activeNotice?.isInProgress == true)
        XCTAssertNotNil(cloud.error)
        XCTAssertNil(store.activeNotice)
        XCTAssertFalse(store.notifications.events.contains { $0.message == "Синхронизация завершена" })
    }

    func testReloadReportsSuccessEvenWhenDataIsUnchanged() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { request in
            let response = request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":0}" : "[]"
            return (200, Data(response.utf8))
        }
        await cloud.synchronize(notifyResult: true)
        XCTAssertEqual(store.activeNotice?.message, "Синхронизация с облаком завершена")
        XCTAssertEqual(store.activeNotice?.kind, .success)
        XCTAssertEqual(store.notifications.events.count, 1)
        XCTAssertFalse(cloud.busy)
    }

    func testReloadReportsEachServerFailureWithoutDuplicateErrors() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { _ in (503, Data("{\"message\":\"Test offline\"}".utf8)) }
        for _ in 0..<2 {
            await cloud.synchronize(notifyResult: true)
            XCTAssertEqual(store.activeNotice?.message, "Не удалось синхронизироваться с облаком")
            XCTAssertEqual(store.activeNotice?.kind, .error)
            XCTAssertEqual(store.activeNotice?.detail, cloud.error)
            XCTAssertFalse(store.isDeferringUpdates)
        }
        XCTAssertEqual(store.notifications.events.count, 2)
        XCTAssertTrue(store.notifications.events.allSatisfy { $0.kind == .error })
    }

    func testReloadReportsRepeatedConnectionFailuresAndThenRecovery() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        for _ in 0..<2 {
            await cloud.synchronize(notifyResult: true)
            XCTAssertEqual(store.activeNotice?.message, "Не удалось синхронизироваться с облаком")
            XCTAssertEqual(store.activeNotice?.kind, .error)
        }
        XCTAssertEqual(store.notifications.events.filter { $0.connectionState == .lost }.count, 1)
        XCTAssertEqual(store.notifications.events.filter { $0.message == "Не удалось синхронизироваться с облаком" }.count, 2)
        SyncStubProtocol.handler = { request in
            let response = request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":0}" : "[]"
            return (200, Data(response.utf8))
        }
        await cloud.synchronize(notifyResult: true)
        XCTAssertEqual(store.activeNotice?.message, "Синхронизация с облаком завершена")
        XCTAssertEqual(store.activeNotice?.kind, .success)
        XCTAssertNil(cloud.error)
        XCTAssertEqual(store.notifications.events.filter { $0.connectionState == .restored }.count, 1)
    }

    func testEmptyManualAndBackgroundChecksDoNotCreateNotices() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { request in
            let response = request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":0}" : "[]"
            return (200, Data(response.utf8))
        }
        var displayed: [AppNotification] = []
        let observation = store.$activeNotice.compactMap { $0 }.sink { displayed.append($0) }
        await cloud.synchronize()
        await cloud.synchronize(inBackground: true)
        XCTAssertTrue(displayed.isEmpty)
        XCTAssertTrue(store.notifications.events.isEmpty)
        XCTAssertNil(store.activeNotice)
        withExtendedLifetime(observation) {}
    }

    func testPreviouslyReportedIncompleteWalletPurchaseDoesNotReannounce() async throws {
        defer { try? cleanup() }
        try await prepare()
        let data = Data("[{\"id\":\"\(UUID())\",\"merchant\":\"\",\"amount\":\"\",\"currency\":\"\",\"account_id\":\"\(UUID())\",\"date\":\"2026-10-23T12:00:00Z\",\"label\":\"Test phone\"}]".utf8)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let captures = try decoder.decode([CloudCapture].self, from: data)
        store.reconcileWallet(captures, householdID: householdID)
        store.notifications.markAllRead()
        SyncStubProtocol.handler = { request in
            (200, request.url!.lastPathComponent == "mora_get_status"
                ? Data("{\"version\":1,\"pending_count\":1}".utf8) : data)
        }
        var displayed: [AppNotification] = []
        let observation = store.$activeNotice.compactMap { $0 }.sink { displayed.append($0) }
        await cloud.synchronize()
        await cloud.synchronize(inBackground: true)
        XCTAssertTrue(displayed.isEmpty)
        XCTAssertEqual(cloud.pending.count, 1)
        XCTAssertEqual(store.notifications.events.count, 1)
        XCTAssertEqual(store.notifications.unreadCount, 0)
        withExtendedLifetime(observation) {}
    }

    func testCancelledBatchClearsProgressAndReleasesDeferredUpdates() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "EUR test", currency: "EUR")]
        let quoting = expectation(description: "Conversion started")
        try await prepare(ledger: ledger, walletRate: { _, _, _, _ in
            quoting.fulfill()
            try await Task.sleep(for: .seconds(10))
            throw CancellationError()
        })
        let captures = "[{\"id\":\"\(UUID())\",\"merchant\":\"Test\",\"amount\":\"$10\",\"currency\":\"USD\",\"account_id\":\"\(ledger.accounts[0].id)\",\"date\":\"2026-10-23T12:00:00Z\",\"label\":\"Test phone\"}]"
        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":1}" : captures).utf8))
        }
        let syncing = Task { await cloud.synchronize(inBackground: true) }
        await fulfillment(of: [quoting], timeout: 2)
        XCTAssertEqual(store.activeNotice?.isInProgress, true)
        syncing.cancel()
        await syncing.value
        XCTAssertFalse(store.isDeferringUpdates)
        XCTAssertFalse(store.activeNotice?.isInProgress == true)
        XCTAssertNil(cloud.error)
        XCTAssertFalse(store.notifications.events.contains { $0.message == "Синхронизация завершена" })
    }

    func testCancelledNetworkRequestDoesNotReportAnErrorAndNextSyncSucceeds() async throws {
        defer { try? cleanup() }
        try await prepare()
        SyncStubProtocol.handler = { _ in throw URLError(.cancelled) }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error)
        XCTAssertFalse(store.isDeferringUpdates)
        XCTAssertTrue(store.notifications.events.isEmpty)
        let log = try String(contentsOf: directory.appendingPathComponent("cloud-sync-diagnostics.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("event=rpc-mora_get_status-failed"))
        XCTAssertTrue(log.contains("event=sync-snapshot-failed"))
        XCTAssertTrue(log.contains("error=url--999"))
        XCTAssertFalse(log.contains("test-access"))
        XCTAssertFalse(log.contains("test@example.test"))

        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":0}" : "[]").utf8))
        }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error)
        XCTAssertTrue(store.notifications.events.isEmpty)
    }

    func testDiagnosticsDoesNotIncludeErrorDescriptionOrGrowWithoutBound() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MoraSyncTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = CloudSyncDiagnostics(directory: directory)
        log.record("test", error: NSError(domain: "private-domain", code: 1, userInfo: [NSLocalizedDescriptionKey: "private transaction"]))
        let file = directory.appendingPathComponent("cloud-sync-diagnostics.log")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("private transaction"))
        try Data(repeating: 65, count: 512 * 1024).write(to: file)
        log.record("after-limit")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("event=after-limit"))
        XCTAssertLessThan(text.utf8.count, 1024)
    }

    func testCancelledWalletRateDoesNotMarkPurchaseForReview() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "EUR test", currency: "EUR")]
        try await prepare(ledger: ledger, walletRate: { _, _, _, _ in throw URLError(.cancelled) })
        let captures = "[{\"id\":\"\(UUID())\",\"merchant\":\"Test\",\"amount\":\"$10\",\"currency\":\"USD\",\"account_id\":\"\(ledger.accounts[0].id)\",\"date\":\"2026-10-23T12:00:00Z\",\"label\":\"Test phone\"}]"
        SyncStubProtocol.handler = { request in
            (200, Data((request.url!.lastPathComponent == "mora_get_status" ? "{\"version\":1,\"pending_count\":1}" : captures).utf8))
        }
        await cloud.synchronize(inBackground: true)
        XCTAssertNil(cloud.error)
        XCTAssertTrue(cloud.pending.isEmpty)
        XCTAssertFalse(store.isDeferringUpdates)
        XCTAssertFalse(store.notifications.events.contains { $0.kind == .error || $0.kind == .review })
    }

    func testDeferredPresentationPreservesConcurrentEditsAndPublishesLatestSnapshot() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "Original")]
        try await prepare(ledger: ledger)
        var visibleNames: [String] = []
        let observation = store.$ledger.dropFirst().sink { visibleNames.append($0.accounts[0].name) }
        store.beginDeferredUpdates()
        expectTrue(await store.update { $0.accounts[0].name = "First edit" })
        await store.reloadFromDisk()
        expectTrue(await store.update { $0.accounts[0].name = "Latest edit" })
        XCTAssertEqual(store.ledger.accounts[0].name, "Original")
        await store.endDeferredUpdates()
        XCTAssertEqual(visibleNames, ["Latest edit"])
        XCTAssertEqual(store.ledger.accounts[0].name, "Latest edit")
        withExtendedLifetime(observation) {}
    }

    func testFullReviewSavesAllFieldsAndCanRetryWithoutDuplicating() async throws {
        defer { try? cleanup() }
        var ledger = Ledger.empty
        ledger.accounts = [Account(name: "EUR test", currency: "EUR")]
        try await prepare(ledger: ledger)
        let id=UUID(), account=ledger.accounts[0].id
        let captureJSON="[{\"id\":\"\(id)\",\"merchant\":\"Test cafe\",\"amount\":\"$31.54\",\"currency\":\"\",\"account_id\":\"\(account)\",\"date\":\"2026-10-16T20:19:00Z\",\"label\":\"Test phone\"}]"
        let decoder=JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let capture=try decoder.decode([CloudCapture].self, from: Data(captureJSON.utf8))[0]
        var transaction=FinanceCore.Transaction(date:capture.date, merchant:"Edited · Apple Wallet · Test phone · 20:19", amount:Decimal(string:"-28.39")!,
            accountID:account, categoryID:ledger.categories[0].id, note:"Reviewed note", tags:["Apple Wallet","custom"])
        transaction.conversion=try decoder.decode(CardConversion.self, from: Data("{\"originalAmount\":-31.54,\"originalCurrency\":\"USD\",\"accountCurrency\":\"EUR\",\"rate\":0.9,\"date\":\"2026-10-16T20:19:00Z\",\"provider\":\"Visa\"}".utf8))
        let prepared=try WalletReviewDraft.transaction(transaction, for:capture, in:store.ledger)
        var remote=CloudMerge.shared(store.ledger); remote.transactions=[prepared]
        var version = 1
        func envelope() throws -> Data {
            let snapshot = String(decoding: try LedgerFile.encode(remote), as: UTF8.self)
            return Data("{\"household_id\":\"\(householdID)\",\"name\":\"Test\",\"version\":\(version),\"snapshot\":\(snapshot)}".utf8)
        }
        struct Request: Decodable { let p_capture_id:UUID; let p_transaction:FinanceCore.Transaction }
        var reviewed=false, saves=0
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200,Data("{\"version\":\(version),\"pending_count\":\(reviewed ? 0 : 1)}".utf8))
            case "mora_review_capture":
                let body=try decoder.decode(Request.self,from:SyncStubProtocol.requestBody(request))
                XCTAssertEqual(body.p_capture_id,id); XCTAssertEqual(body.p_transaction,prepared)
                if !reviewed { version = 2 }
                reviewed=true; saves += 1
                return (200, try envelope())
            case "mora_collect_wallet_import":
                return (200, try walletImportResponse(&remote, version: &version, householdID: self.householdID))
            default: return (200,Data((reviewed ? "[]" : captureJSON).utf8))
            }
        }
        await cloud.synchronize(inBackground:true)
        let first=await cloud.review(capture,transaction:transaction)
        XCTAssertTrue(first); XCTAssertEqual(store.ledger.transactions.map { value in var original = value; original.importBatchID = nil; return original },[prepared]); XCTAssertTrue(cloud.pending.isEmpty)
        let retry=await cloud.review(capture,transaction:transaction)
        XCTAssertTrue(retry); XCTAssertEqual(saves,2); XCTAssertEqual(store.ledger.transactions.map { value in var original = value; original.importBatchID = nil; return original },[prepared])
        XCTAssertNil(cloud.error)
    }

    func testFailedReviewKeepsTheCaptureAndDoesNotSaveAPartialLocalTransaction() async throws {
        defer { try? cleanup() }
        var ledger=Ledger.empty; ledger.accounts=[Account(name:"Test")]
        try await prepare(ledger:ledger)
        let captureJSON="[{\"id\":\"\(UUID())\",\"merchant\":\"Test\",\"amount\":\"10\",\"currency\":\"RUB\",\"account_id\":\"\(ledger.accounts[0].id)\",\"date\":\"2026-10-16T20:19:00Z\",\"label\":\"Test phone\"}]"
        SyncStubProtocol.handler = { request in
            switch request.url!.lastPathComponent {
            case "mora_get_status": return (200,Data("{\"version\":1,\"pending_count\":1}".utf8))
            case "mora_review_capture": return (503,Data("{\"message\":\"Test offline\"}".utf8))
            default: return (200,Data(captureJSON.utf8))
            }
        }
        await cloud.synchronize(inBackground:true)
        let capture=try XCTUnwrap(cloud.pending.first), before=store.ledger
        let value=FinanceCore.Transaction(date:capture.date,merchant:"Test",amount:-10,accountID:ledger.accounts[0].id)
        let result=await cloud.review(capture,transaction:value)
        XCTAssertFalse(result); XCTAssertEqual(store.ledger,before); XCTAssertEqual(cloud.pending,[capture])
        XCTAssertNotNil(store.error)
    }
}

@MainActor
private final class WalletSettingsNavigationState: ObservableObject {
    @Published var page: Page = .overview
}

@MainActor
private struct WalletSettingsNavigationHarness: View {
    @ObservedObject var navigation: WalletSettingsNavigationState
    let store: FinanceStore
    let cloud: CloudSync
    @State private var page: Page = .overview
    var body: some View {
        ContentView(page: $page, sheet: .constant(nil))
            .environmentObject(store).environmentObject(cloud).environmentObject(MerchantCategorizer())
            .preferredColorScheme(.dark).tint(.moraGreen)
            .onChange(of: navigation.page) { _, value in page = value }
            .onChange(of: page) { _, value in navigation.page = value }
    }
}

@MainActor
private final class FlippedReviewDocument: NSView {
    override var isFlipped: Bool { true }
}

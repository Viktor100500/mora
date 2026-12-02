import SwiftUI
import UIKit
import FinanceCore
import Security
import CryptoKit

/// The iPhone side of the optional household database. It speaks the same RPC
/// protocol as the Mac app: three-way merge against the last acknowledged
/// snapshot, Wallet inbox review and automatic booking of complete purchases.
@MainActor
final class CloudSync: ObservableObject {
    @Published private(set) var configured = false
    @Published private(set) var signedIn = false
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published private(set) var email = ""
    @Published private(set) var householdName = ""
    @Published private(set) var householdID: UUID?
    @Published private(set) var households: [CloudHousehold] = []
    @Published private(set) var pending: [CloudCapture] = []
    @Published private(set) var captureDuplicates: [CloudCaptureDuplicate] = []
    /// Complete Wallet purchases are being booked; they are not shown for review meanwhile.
    @Published private(set) var processingWallet = false
    @Published private(set) var walletCards: [CloudWalletCard] = []
    @Published private(set) var lastSync: Date?
    @Published private(set) var conflict = false
    @Published var error: String?
    @Published var invitation: String?
    /// What a Mac sent when the project does not allow signing in without a password.
    @Published var pairingPrefill: PairingInvitation?
    @Published private(set) var agents: [CloudAgentConnection] = []
    /// Shown once after connecting an agent: only its hash stays in the database.
    @Published var newAgentURL: URL?
    private weak var store: FinanceStore?
    private let transport: URLSession
    private var session: CloudSession?
    private var settings: Settings?
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var failureCount = 0
    private var nextAttempt = Date.distantPast
    /// Successful polls in a row that found nothing new.
    private var idlePolls = 0
    private var changedDuringSync = false
    /// The ledger file and household version last found identical to the checkpoint.
    private var verified: (stamp: LedgerStamp, version: Int64)?
    /// The whole server inbox; `pending` shows only the purchases that need the user.
    private var inbox: [CloudCapture] = []
    private var attemptedCaptures: Set<UUID> = []
    private var rejectedCaptures: [UUID: CloudCapture] = [:]
    /// Captures the user deleted that the server has not confirmed yet: a sync in between must not bring them back.
    private var dismissing: Set<UUID> = []
    /// Purchases open in the review form: automatic booking leaves them to the user.
    private var reviewing: Set<UUID> = []
    private var synchronizing = false
    private var bookingWallet = false
    private var hasAutomaticPurchases = false

    init(transport: URLSession = .shared) { self.transport = transport }

    private struct Settings: Codable, Sendable {
        var configuration: CloudConfiguration
        var email: String
        var userID: UUID
        var householdID: UUID?
        var householdName: String
        var enabled: Bool
    }
    private struct Checkpoint: Codable, Sendable {
        let projectURL: URL
        let userID: UUID
        let envelope: CloudEnvelope
    }
    private struct HouseholdBody: Encodable, Sendable { let p_household_id: UUID }
    private struct WalletImportResult: Decodable, Sendable { let envelope: CloudEnvelope; let batch_id: UUID? }
    private struct Status: Decodable, Sendable { let version: Int64; let pending_count: Int }
    private struct CreateBody: Encodable, Sendable { let p_name: String; let p_snapshot: Ledger }
    private struct SaveBody: Encodable, Sendable { let p_household_id: UUID; let p_version: Int64; let p_snapshot: Ledger }
    private struct ResolveBody: Encodable, Sendable {
        let p_household_id: UUID; let p_capture_id: UUID; let p_account_id: UUID
        let p_amount: String; let p_merchant: String; let p_dismiss: Bool
    }
    private struct LinkCardBody: Encodable, Sendable {
        let p_household_id: UUID; let p_card_id: UUID; let p_account_id: UUID?
        // Explicit null: PostgREST matches functions by argument names.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(p_household_id, forKey: .p_household_id); try c.encode(p_card_id, forKey: .p_card_id)
            if let p_account_id { try c.encode(p_account_id, forKey: .p_account_id) } else { try c.encodeNil(forKey: .p_account_id) }
        }
        private enum CodingKeys: String, CodingKey { case p_household_id, p_card_id, p_account_id }
    }
    private struct AgentBody: Encodable, Sendable { let p_household_id: UUID; let p_label: String }
    private struct CardAccountsBody: Encodable, Sendable { let p_household_id: UUID; let p_card_id: UUID; let p_account_ids: [UUID] }
    /// Either `p_card_id`, or the phone key and card label of a card the server may not know yet.
    private struct ConfigureCardBody: Encodable, Sendable {
        let p_household_id: UUID; let p_card_id: UUID?; let p_token_id: UUID?; let p_card: String?
        let p_account_id: UUID; let p_account_ids: [UUID]
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(p_household_id, forKey: .p_household_id)
            try c.encode(p_card_id, forKey: .p_card_id); try c.encode(p_token_id, forKey: .p_token_id); try c.encode(p_card, forKey: .p_card)
            try c.encode(p_account_id, forKey: .p_account_id); try c.encode(p_account_ids, forKey: .p_account_ids)
        }
        private enum CodingKeys: String, CodingKey { case p_household_id, p_card_id, p_token_id, p_card, p_account_id, p_account_ids }
    }
    private struct RevokeAgentBody: Encodable, Sendable { let p_token_id: UUID }
    private struct ReviewBody: Encodable, Sendable {
        let p_household_id: UUID; let p_capture_id: UUID; let p_transaction: Transaction
    }

    var projectURL: String { settings?.configuration.projectURL.absoluteString ?? "" }
    var publicKey: String { settings?.configuration.publicKey ?? "" }
    private var directory: URL? { store?.fileURL.deletingLastPathComponent() }
    private var configURL: URL? { directory?.appendingPathComponent("cloud-settings.json") }
    private var checkpointURL: URL? { directory?.appendingPathComponent("cloud-checkpoint.json") }
    /// iOS moves the data container on every app update, so the account uses the
    /// path inside the container; an absolute path lost the session after updates.
    private var keychainAccount: String {
        var path = directory?.standardizedFileURL.path ?? ""
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        if path.hasPrefix(home + "/") { path = "~" + path.dropFirst(home.count) }
        return "session-" + SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Lifecycle

    func prepare(store: FinanceStore) async {
        self.store = store
        await load()
        // The foreground task owns synchronization; preparation never waits for Wallet.
    }
    /// Polls while the scene is active; the caller cancels it in the background.
    func run() async {
        // Returning to the app retries at once instead of waiting out an old backoff.
        nextAttempt = .distantPast; idlePolls = 0
        while !Task.isCancelled {
            if let store, enabled && signedIn && !store.isDemo && Date() >= nextAttempt { await synchronize(inBackground: true) }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
        }
    }
    /// A local edit goes out right away instead of waiting for the next poll or a network backoff.
    func localChanged() {
        guard let store, enabled && signedIn && !store.isDemo else { return }
        failureCount = 0; nextAttempt = .distantPast; idlePolls = 0
        Task { await synchronize(inBackground: true) }
    }
    /// Leaving the app cancels the polling loop, so an edit saved just before
    /// closing the app gets background time to reach the household.
    func finishInBackground() {
        guard let store, enabled && signedIn && !store.isDemo else { return }
        let work = Task { await synchronize(inBackground: true, waitForCurrent: true) }
        // The assertion is released in the expiration handler too: the sync may be inside
        // file work that cannot be cancelled, and iOS ends an app that keeps it past the limit.
        let assertion = BackgroundAssertion()
        assertion.id = UIApplication.shared.beginBackgroundTask(withName: "Mora cloud sync") {
            work.cancel()
            Task { @MainActor in assertion.end() }
        }
        Task {
            await work.value
            assertion.end()
        }
    }
    private func load() async {
        guard let configURL, settings == nil else { return }
        let account = keychainAccount
        do {
            let loaded: (Settings, CloudSession?)? = try await BackgroundWork.credentials.perform {
                guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
                let stored = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: configURL))
                _ = try CloudConfiguration(projectURL: stored.configuration.projectURL, publicKey: stored.configuration.publicKey)
                var session = try CloudKeychain.read(account: account).map { try JSONDecoder().decode(CloudSession.self, from: $0) }
                if session == nil, let moved = CloudKeychain.session(of: stored.userID) {
                    // Saved under an earlier container path: keep the user signed in.
                    try CloudKeychain.write(JSONEncoder().encode(moved.session), account: account)
                    for old in moved.accounts where old != account { try? CloudKeychain.delete(account: old) }
                    session = moved.session
                }
                if let session, session.user.id != stored.userID { throw LedgerError.invalid("Облачная сессия относится к другому пользователю. Войдите повторно.") }
                return (stored, session)
            }
            guard let (stored, loadedSession) = loaded else { return }
            settings = stored; configured = true; email = stored.email; householdID = stored.householdID
            householdName = stored.householdName; enabled = stored.enabled
            session = loadedSession; signedIn = loadedSession != nil
        } catch { self.error = error.localizedDescription }
    }
    private func write<T: Encodable & Sendable>(_ value: T, to url: URL) async throws {
        try await BackgroundWork.shared.perform {
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(value).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
    private func persistSettings() async throws {
        guard let settings, let configURL else { return }
        try await write(settings, to: configURL)
    }
    private func persistSession(_ value: CloudSession) async throws {
        let account = keychainAccount
        try await BackgroundWork.credentials.perform { try CloudKeychain.write(JSONEncoder().encode(value), account: account) }
        session = value
        if !signedIn { signedIn = true }
    }

    private func operation(inBackground: Bool = false, waitForCurrent: Bool = false, reportSyncResult: Bool = false, _ action: () async throws -> Void) async {
        if inBackground && !waitForCurrent && operationInProgress { return }
        // A tap during a background request waits instead of being dropped.
        while operationInProgress {
            await withCheckedContinuation { operationWaiters.append($0) }
            if Task.isCancelled { return }
        }
        guard !Task.isCancelled else { return }
        operationInProgress = true
        if !inBackground { busy = true }
        defer {
            operationInProgress = false
            if !inBackground { busy = false }
            let waiters = operationWaiters
            operationWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            // A complete purchase seen outside synchronization is booked right after it.
            if hasAutomaticPurchases && !synchronizing && Date() >= nextAttempt {
                nextAttempt = .distantPast
                Task { await self.synchronize(inBackground: true) }
            }
        }
        let earlierToast = store?.toast?.id
        do {
            try await action()
            if error != nil { error = nil }
            // A Wallet import toast shown by this sync already reports the result and offers Undo.
            if reportSyncResult && store?.toast.map({ $0.id == earlierToast }) ?? true {
                store?.showToast(L("Синхронизация с облаком завершена"),
                    detail: pending.isEmpty ? nil : L("Покупок на проверке: \(pending.count)"))
            }
        } catch let error where error is CancellationError || (error as? URLError)?.code == .cancelled {
            if reportSyncResult { store?.showToast(L("Синхронизация с облаком отменена"), kind: .warning) }
        } catch {
            if reportSyncResult {
                store?.showToast(L("Не удалось синхронизироваться с облаком"), detail: error.localizedDescription, kind: .error)
            }
            if inBackground && Self.isConnectionError(error) { return }
            if self.error != error.localizedDescription { self.error = error.localizedDescription }
        }
    }
    static func isConnectionError(_ error: Error) -> Bool {
        let value = error as NSError
        if value.domain == NSURLErrorDomain {
            return [NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut,
                    NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed].contains(value.code)
        }
        if let underlying = value.userInfo[NSUnderlyingErrorKey] as? Error { return isConnectionError(underlying) }
        return false
    }
    private func rpc<B: Encodable & Sendable, R: Decodable & Sendable>(_ function: String, _ body: B) async throws -> R {
        guard let settings, var session else { throw CloudAPIError.unauthorized }
        let api = CloudAPI(configuration: settings.configuration, transport: transport)
        if session.expires_at < Date().timeIntervalSince1970 + 60 {
            session = try await refreshedSession(api, token: session.refresh_token); try await persistSession(session)
        }
        do { return try await api.rpc(function, body, accessToken: session.access_token) }
        catch CloudAPIError.unauthorized {
            let refreshed = try await refreshedSession(api, token: session.refresh_token); try await persistSession(refreshed)
            return try await api.rpc(function, body, accessToken: refreshed.access_token)
        }
    }
    private func refreshedSession(_ api: CloudAPI, token: String) async throws -> CloudSession {
        do { return try await api.refresh(token) }
        catch CloudAPIError.unauthorized { signedIn = false; throw CloudAPIError.unauthorized }
        catch CloudAPIError.response(let code, let detail) {
            if code == 400 || code == 403 { signedIn = false }
            throw CloudAPIError.response(code, detail)
        }
    }

    // MARK: Account and household

    func signIn(url: String, key: String, email: String, password: String) async {
        await operation {
            guard let projectURL = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw CloudAPIError.invalidResponse }
            let configuration = try CloudConfiguration(projectURL: projectURL, publicKey: key)
            let value = try await CloudAPI(configuration: configuration, transport: self.transport)
                .signIn(email: email.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
            // Reauthentication may resume only the same user's same project.
            let sameIdentity = self.settings?.userID == value.user.id && self.settings?.configuration == configuration
            if self.settings?.householdID != nil && !sameIdentity {
                throw LedgerError.invalid("Сначала отключите текущую общую базу, чтобы войти в другой проект или аккаунт.")
            }
            try await self.persistSession(value)
            if !sameIdentity {
                self.settings = Settings(configuration: configuration, email: value.user.email ?? email, userID: value.user.id,
                                         householdID: nil, householdName: "", enabled: false)
            }
            self.configured = true; self.email = value.user.email ?? email
            try await self.persistSettings()
            self.households = try await self.rpc("mora_list_households", [String: String]())
        }
    }
    func refreshLists() async {
        await operation {
            self.households = try await self.rpc("mora_list_households", [String: String]())
            if let id = self.householdID { try await self.loadLists(id) }
        }
    }
    private func loadLists(_ id: UUID) async throws {
        try await loadWalletCards(id)
        _ = try await loadPending(id)
    }
    /// Cards need the Wallet cards migration; an older server simply has none.
    private func loadWalletCards(_ id: UUID) async throws {
        do {
            let cards: [CloudWalletCard] = try await rpc("mora_list_wallet_cards", HouseholdBody(p_household_id: id))
            if walletCards != cards { walletCards = cards }
        } catch CloudAPIError.response(let code, _) where code == 404 {
            if !walletCards.isEmpty { walletCards = [] }
        }
    }
    @discardableResult
    private func loadPending(_ id: UUID) async throws -> Bool {
        var captures: [CloudCapture] = try await rpc("mora_list_pending", HouseholdBody(p_household_id: id))
        do {
            let duplicates: [CloudCaptureDuplicate] = try await rpc("mora_list_capture_duplicates", HouseholdBody(p_household_id: id))
            let duplicateIDs = Set(duplicates.map(\.id))
            captures.removeAll { duplicateIDs.contains($0.id) }
            BankAlertDelivery.reconcileDuplicates(duplicates)
            if captureDuplicates != duplicates { captureDuplicates = duplicates }
        } catch CloudAPIError.response(let code, _) where code == 404 { }
        rejectedCaptures = rejectedCaptures.filter { _, rejected in captures.contains(rejected) }
        let knownCards = Set(walletCards.map(\.id))
        if captures.contains(where: { $0.card_id.map { !knownCards.contains($0) } ?? false }) { try await loadWalletCards(id) }
        let changed = inbox != captures
        inbox = captures
        attemptedCaptures.formIntersection(captures.map(\.id))
        publishPending()
        return changed
    }
    /// Complete purchases stay out of the review inbox until automatic booking has tried them,
    /// so a purchase that is about to be booked never asks the user to check it.
    private func publishPending() {
        let visible = inbox.filter { !dismissing.contains($0.id) }
        let shown = enabled ? visible.filter { capture in
            attemptedCaptures.contains(capture.id) || store.map { !WalletReviewDraft.canBookAutomatically(capture, in: $0.ledger) } ?? true
        } : visible
        if pending != shown { pending = shown }
        hasAutomaticPurchases = enabled && shown.count < visible.count
        // Waiting for connectivity/backoff is not active purchase loading.
        let processing = bookingWallet && hasAutomaticPurchases
        if processingWallet != processing { withAnimation(.spring(duration: 0.35)) { processingWallet = processing } }
    }
    private func diskLedger() async throws -> Ledger {
        guard let store, !store.isDemo else { throw LedgerError.invalid("Сначала начните свой учет и создайте счет. Демо в облако не загружается.") }
        let url = store.fileURL
        return try await BackgroundWork.shared.perform { try LedgerFile.decode(Data(contentsOf: url)) }
    }
    private func saveCheckpoint(_ envelope: CloudEnvelope) async throws {
        guard let settings, let checkpointURL else { throw CloudAPIError.invalidResponse }
        try await write(Checkpoint(projectURL: settings.configuration.projectURL, userID: settings.userID, envelope: envelope), to: checkpointURL)
    }
    private func checkpoint() async throws -> Checkpoint {
        guard let settings, let checkpointURL else { throw CloudAPIError.invalidResponse }
        let cp = try await BackgroundWork.shared.perform {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(Checkpoint.self, from: Data(contentsOf: checkpointURL))
        }
        guard cp.projectURL == settings.configuration.projectURL, cp.userID == settings.userID,
              cp.envelope.household_id == householdID else {
            throw LedgerError.invalid("Снимок синхронизации не соответствует общей базе. Отключите облако и заново подключитесь к выбранной базе.")
        }
        return cp
    }
    private func attach(_ envelope: CloudEnvelope) async throws {
        try await BackgroundWork.shared.perform { try envelope.snapshot.validate() }
        // Checkpoint precedes activation: a missing checkpoint never uploads local data blindly.
        try await saveCheckpoint(envelope)
        settings?.householdID = envelope.household_id; settings?.householdName = envelope.name; settings?.enabled = true
        try await persistSettings()
        householdID = envelope.household_id; householdName = envelope.name; enabled = true
        lastSync = Date(); conflict = false; nextAttempt = .distantPast; failureCount = 0
        await store?.reloadFromDisk()
    }
    func createHousehold(name: String) async {
        await operation {
            let initial = try await self.diskLedger()
            let envelope: CloudEnvelope = try await self.rpc("mora_create_household", CreateBody(p_name: name, p_snapshot: CloudMerge.shared(initial)))
            try await self.attach(envelope)
            try await self.loadLists(envelope.household_id)
        }
    }
    func join(code: String) async {
        await operation {
            _ = try await self.diskLedger()
            let envelope: CloudEnvelope = try await self.rpc("mora_join_household", ["p_code": code.trimmingCharacters(in: .whitespacesAndNewlines)])
            try await self.adopt(envelope)
            try await self.loadLists(envelope.household_id)
        }
    }
    /// Joins the household a nearby Mac approved, signing in anonymously unless
    /// this iPhone is already signed in to that project. Returns false when the
    /// project needs a regular sign-in; the form is then prefilled with `pairingPrefill`.
    func connect(_ pairing: PairingInvitation) async -> Bool {
        var joined = false
        await operation {
            _ = try await self.diskLedger()
            let configuration = try pairing.configuration()
            if self.householdID != nil { throw LedgerError.invalid("Сначала отключите текущую общую базу.") }
            if !(self.signedIn && self.settings?.configuration == configuration) {
                let value: CloudSession
                do { value = try await CloudAPI(configuration: configuration, transport: self.transport).signInAnonymously() }
                catch CloudAPIError.response(let code, _) where [400, 403, 422].contains(code) {
                    self.pairingPrefill = pairing
                    throw LedgerError.invalid("В проекте Supabase выключен анонимный вход. Войдите своим пользователем — адрес, ключ и код приглашения уже подставлены.")
                }
                try await self.persistSession(value)
                self.settings = Settings(configuration: configuration, email: value.user.email ?? "", userID: value.user.id,
                                         householdID: nil, householdName: "", enabled: false)
                self.configured = true; self.email = value.user.email ?? ""
                try await self.persistSettings()
            }
            let envelope: CloudEnvelope = try await self.rpc("mora_join_household", ["p_code": pairing.invitation])
            try await self.adopt(envelope)
            try await self.loadLists(envelope.household_id)
            self.pairingPrefill = nil
            joined = true
        }
        return joined
    }
    func openHousehold(_ id: UUID) async {
        await operation {
            _ = try await self.diskLedger()
            let envelope: CloudEnvelope = try await self.rpc("mora_get_household", HouseholdBody(p_household_id: id))
            try await self.adopt(envelope)
            try await self.loadLists(id)
        }
    }
    /// Replaces the iPhone's ledger with the household. The previous file is archived first.
    private func adopt(_ envelope: CloudEnvelope) async throws {
        guard let store else { return }
        let url = store.fileURL
        _ = try await BackgroundWork.shared.perform { try LedgerFile.adoptCloud(envelope.snapshot, at: url) }
        try await attach(envelope)
    }

    // MARK: Synchronization

    /// Pull to refresh. SwiftUI cancels a refresh action when the screen is rebuilt
    /// while it runs, which aborted the request; the sync runs on its own task instead.
    func refresh() async {
        await Task { await self.synchronize(notifyResult: true) }.value
    }
    /// `notifyResult` reports the outcome of a sync the user asked for (pull to refresh, Sync now),
    /// like Reload on the Mac; routine polling stays quiet.
    func synchronize(inBackground: Bool = false, waitForCurrent: Bool = false, notifyResult: Bool = false) async {
        guard enabled, householdID != nil else { return }
        await operation(inBackground: inBackground, waitForCurrent: waitForCurrent, reportSyncResult: notifyResult) {
            guard let store = self.store, let id = self.householdID else { return }
            // Copy-on-write: the set of ids is built only if the sync changed the ledger.
            let original = store.ledger.transactions, originalRevision = store.revision
            self.synchronizing = true
            defer { self.synchronizing = false }
            do {
                try await self.syncNow()
                try await self.bookWalletPurchases()
                try await self.loadWalletCards(id)
                self.failureCount = 0
                // With nothing arriving the poll slows down: 8 s for the first minute, then
                // 16 s, then 32 s. A local edit, a refresh or reopening the app syncs at once.
                self.idlePolls = store.revision == originalRevision && !self.changedDuringSync ? self.idlePolls + 1 : 0
                self.changedDuringSync = false
                self.nextAttempt = Date().addingTimeInterval(self.idlePolls < 8 ? 8 : self.idlePolls < 24 ? 15 : 30)
            } catch {
                self.failureCount += 1
                // Unbooked purchases wait for the retry without a banner that never ends.
                if self.processingWallet { withAnimation { self.processingWallet = false } }
                // Without a network the next try stays close: the subway rarely lasts five minutes.
                let limit: Double = Self.isConnectionError(error) ? 30 : 300
                self.nextAttempt = Date().addingTimeInterval(min(limit, 8 * pow(2, Double(min(self.failureCount, 5)))))
                throw error
            }
            guard store.revision != originalRevision else { return }
            let originalIDs = Set(original.map(\.id))
            let added = store.ledger.transactions.filter { !originalIDs.contains($0.id) && $0.externalID?.hasPrefix("wallet:") == true }
            if !added.isEmpty {
                store.showToast(L("Загружено из Apple Shortcuts: \(added.count)"), detail: added.prefix(3).map(\.merchant).joined(separator: " · "), undoable: true)
            }
        }
    }
    private func syncNow() async throws {
        guard let id = householdID, let store else { return }
        let saved = try await checkpoint().envelope
        let base = saved.snapshot
        let status: Status = try await rpc("mora_get_status", HouseholdBody(p_household_id: id))
        // Reading and comparing the whole ledger file every poll kept the CPU busy while
        // nothing changed. The file's modification stamp tells when it has to be read again.
        let url = store.fileURL
        let stamp = await BackgroundWork.shared.perform { LedgerStamp(url) }
        var unchanged = status.version == saved.version && stamp != nil && verified.map { $0.stamp == stamp && $0.version == saved.version } == true
        if !unchanged && status.version == saved.version {
            let initial = try await diskLedger()
            unchanged = try await BackgroundWork.shared.perform { try CloudMerge.same(initial, base) }
            verified = unchanged ? stamp.map { ($0, saved.version) } : nil
        }
        if unchanged {
            if try await loadPending(id) { lastSync = Date(); changedDuringSync = true }
            if conflict { conflict = false }
            if lastSync == nil { lastSync = Date() }
            return
        }
        for _ in 0..<3 {
            try Task.checkCancellation()
            let local = try await diskLedger()
            var remote: CloudEnvelope = try await rpc("mora_get_household", HouseholdBody(p_household_id: id))
            let remoteSnapshot = remote.snapshot
            try await BackgroundWork.shared.perform { try remoteSnapshot.validate() }
            let merged: Ledger
            do { merged = try await BackgroundWork.shared.perform { try CloudMerge.merge(base: base, local: local, remote: remoteSnapshot) } }
            catch {
                if !conflict { conflict = true }
                if let directory { try await write(remote, to: directory.appendingPathComponent("cloud-conflict-remote.json")) }
                throw error
            }
            if try await BackgroundWork.shared.perform({ try !CloudMerge.same(merged, remoteSnapshot) }) {
                let success: Bool = try await rpc("mora_save_household", SaveBody(p_household_id: id, p_version: remote.version, p_snapshot: CloudMerge.shared(merged)))
                if !success { continue }
                remote.version += 1; remote.snapshot = CloudMerge.shared(merged)
            }
            let committedRemote = remote.snapshot, url = store.fileURL
            _ = try await BackgroundWork.shared.perform { try LedgerFile.applyCloud(committedRemote, at: url, mergeAgainst: local) }
            try await saveCheckpoint(remote)
            await store.reloadFromDisk()
            _ = try await loadPending(id)
            lastSync = Date()
            if conflict { conflict = false }
            return
        }
        throw LedgerError.invalid("Общая база сейчас изменяется с другого устройства. Повторим синхронизацию автоматически.")
    }
    /// Complete purchases are booked with the same Visa quote and account fee as on the Mac.
    private func bookWalletPurchases() async throws {
        bookingWallet = true
        publishPending()
        defer { bookingWallet = false; publishPending() }
        guard let id = householdID, let store else { return }
        var firstError: Error?
        for capture in inbox.sorted(by: { $0.date < $1.date }) where !reviewing.contains(capture.id) {
            try Task.checkCancellation()
            guard rejectedCaptures[capture.id] != capture else { continue }
            do {
                let local = try await diskLedger()
                guard let transaction = try await WalletReviewDraft.automaticTransaction(for: capture, in: local, fetch: { amount, from, to, date in
                    try await VisaRateClient.shared.conversion(amount: amount, from: from, to: to, date: date)
                }) else { continue }
                // The editor may have changed local data while the quote was loading.
                let current = try await diskLedger()
                let value = try await BackgroundWork.shared.perform { try WalletReviewDraft.transaction(transaction, for: capture, in: current) }
                let envelope: CloudEnvelope = try await rpc("mora_review_capture", ReviewBody(p_household_id: id, p_capture_id: capture.id, p_transaction: value))
                guard envelope.household_id == id else { throw CloudAPIError.invalidResponse }
                try await BackgroundWork.shared.perform { try envelope.snapshot.validate() }
                let url = store.fileURL
                _ = try await BackgroundWork.shared.perform { try LedgerFile.applyCloud(envelope.snapshot, at: url, mergeAgainst: current) }
                try await saveCheckpoint(envelope)
                await store.reloadFromDisk()
                inbox.removeAll { $0.id == capture.id }
                publishPending()
                lastSync = Date()
            } catch is CancellationError { throw CancellationError() }
            catch {
                // Only a real failure needs review; offline purchases wait for the next attempt.
                if !Self.isConnectionError(error) { attemptedCaptures.insert(capture.id) }
                if (error as? CloudAPIError)?.isCaptureRejection == true {
                    rejectedCaptures[capture.id] = capture
                } else if firstError == nil { firstError = error }
            }
        }
        // Failed captures stay in the server inbox and use the normal sync backoff.
        try await collectWalletImport()
        _ = try await loadPending(id)
        if let firstError { throw firstError }
    }
    private func collectWalletImport() async throws {
        guard let id = householdID, let store else { return }
        let local = try await diskLedger()
        let previouslyBatched = Set(local.importHistory.flatMap { $0.transactions.map(\.id) })
        guard local.transactions.contains(where: { transaction in
            transaction.importBatchID == nil && !previouslyBatched.contains(transaction.id) &&
                transaction.externalID == "wallet:" + transaction.id.uuidString.lowercased()
        }) else { return }
        let result: WalletImportResult = try await rpc("mora_collect_wallet_import", HouseholdBody(p_household_id: id))
        guard result.envelope.household_id == id else { throw CloudAPIError.invalidResponse }
        let url = store.fileURL
        _ = try await BackgroundWork.shared.perform { try LedgerFile.applyCloud(result.envelope.snapshot, at: url, mergeAgainst: local, recordWalletImport: result.batch_id) }
        try await saveCheckpoint(result.envelope)
        await store.reloadFromDisk()
    }

    /// After a conflict: upload this iPhone's version over the household (the remote copy is archived).
    func keepLocalVersion() async {
        await operation {
            guard let id = self.householdID else { return }
            let local = try await self.diskLedger()
            var remote: CloudEnvelope = try await self.rpc("mora_get_household", HouseholdBody(p_household_id: id))
            if let directory = self.directory {
                try await self.write(remote, to: directory.appendingPathComponent("before-cloud-overwrite-\(UUID().uuidString).json"))
            }
            let success: Bool = try await self.rpc("mora_save_household", SaveBody(p_household_id: id, p_version: remote.version, p_snapshot: CloudMerge.shared(local)))
            guard success else { throw LedgerError.invalid("Общая база снова изменилась. Проверьте версии и повторите выбор.") }
            remote.version += 1; remote.snapshot = CloudMerge.shared(local)
            try await self.saveCheckpoint(remote); self.conflict = false; self.lastSync = Date()
        }
    }
    /// After a conflict: replace this iPhone's copy with the household version.
    func useCloudVersion() async {
        guard let id = householdID else { return }
        await openHousehold(id)
    }
    func invite() async {
        await operation {
            guard let id = self.householdID else { return }
            self.invitation = try await self.rpc("mora_create_invitation", HouseholdBody(p_household_id: id))
        }
    }

    // MARK: AI agents

    func loadAgents() async {
        await operation {
            guard let id = self.householdID else { return }
            self.agents = try await self.rpc("mora_list_agent_tokens", HouseholdBody(p_household_id: id))
        }
    }
    func connectAgent(label: String) async {
        await operation {
            guard let id = self.householdID, let configuration = self.settings?.configuration else { return }
            let issued: CloudIssuedToken = try await self.rpc("mora_create_agent_token", AgentBody(p_household_id: id, p_label: label))
            self.newAgentURL = configuration.agentURL(token: issued.token)
            self.agents = try await self.rpc("mora_list_agent_tokens", HouseholdBody(p_household_id: id))
        }
    }
    func revokeAgent(_ agent: CloudAgentConnection) async {
        await operation {
            guard let id = self.householdID else { return }
            let _: Bool = try await self.rpc("mora_revoke_agent_token", RevokeAgentBody(p_token_id: agent.id))
            self.agents = try await self.rpc("mora_list_agent_tokens", HouseholdBody(p_household_id: id))
        }
    }

    // MARK: Wallet inbox

    func linkCard(_ card: UUID, account: UUID?) async {
        await operation {
            guard let id = self.householdID else { return }
            let _: Int = try await self.rpc("mora_link_wallet_card", LinkCardBody(p_household_id: id, p_card_id: card, p_account_id: account))
            try await self.loadWalletCards(id)
            _ = try await self.loadPending(id)
        }
        nextAttempt = .distantPast
        if account != nil { await synchronize(inBackground: true) }
    }
    /// Creates this iPhone's own phone key with its cards and accounts, so the
    /// Wallet action sends purchases itself. Returns whether Apple Pay is now on.
    func enableWalletSender(label: String, cards: [WalletCardAssignment], otherCurrencies: [UUID: [UUID]] = [:]) async -> Bool {
        struct Body: Encodable, Sendable { let p_household_id: UUID; let p_label: String; let p_cards: [WalletCardAssignment] }
        var enabled = false
        await operation {
            guard let id = self.householdID, let configuration = self.settings?.configuration else { throw CloudAPIError.unauthorized }
            try await self.syncNow()
            let issued: CloudIssuedToken = try await self.rpc("mora_create_wallet_setup", Body(p_household_id: id, p_label: label, p_cards: cards))
            let sender = WalletSender(projectURL: configuration.projectURL, publicKey: configuration.publicKey,
                                      token: issued.token, tokenID: issued.id, householdID: id, label: label)
            do { try sender.save() } catch {
                // An unsaved key could never be used: revoke it instead of leaving it active.
                let _: Bool? = try? await self.rpc("mora_revoke_phone_token", RevokeAgentBody(p_token_id: issued.id))
                throw error
            }
            try await self.loadWalletCards(id)
            enabled = true
            // Accounts in other currencies are set per card once the server knows the cards.
            for assignment in cards {
                guard let extra = otherCurrencies[assignment.id], !extra.isEmpty,
                      let card = self.walletCards.first(where: { $0.token_id == issued.id && Self.cardKey($0.card) == Self.cardKey(assignment.card) })
                else { continue }
                let _: Int = try await self.rpc("mora_set_wallet_card_accounts", CardAccountsBody(p_household_id: id, p_card_id: card.id, p_account_ids: extra))
            }
            if !otherCurrencies.isEmpty { try await self.loadWalletCards(id) }
        }
        return enabled
    }
    /// Links a card label to its main account and its accounts in other currencies in one
    /// step. A label the server has not seen yet (a bank message not sent so far) is created
    /// for this iPhone's phone key. Waiting purchases of the card are routed again and the
    /// complete ones are booked by the following synchronization.
    @discardableResult
    func configureCard(_ target: CardLinkTarget, account: UUID, otherCurrencies: [UUID]) async -> Bool {
        var done = false
        await operation {
            guard let id = self.householdID else { throw CloudAPIError.unauthorized }
            // A just created account must reach the shared database before a card can use it.
            try await self.syncNow()
            let body: ConfigureCardBody
            switch target {
            case .card(let card): body = ConfigureCardBody(p_household_id: id, p_card_id: card, p_token_id: nil, p_card: nil,
                                                           p_account_id: account, p_account_ids: otherCurrencies)
            case .label(let token, let name): body = ConfigureCardBody(p_household_id: id, p_card_id: nil, p_token_id: token, p_card: name,
                                                                       p_account_id: account, p_account_ids: otherCurrencies)
            }
            let _: UUID = try await self.rpc("mora_configure_wallet_card", body)
            try await self.loadWalletCards(id)
            _ = try await self.loadPending(id)
            done = true
        }
        if done { nextAttempt = .distantPast; await synchronize(inBackground: true) }
        return done
    }
    func holdForReview(_ id: UUID, _ hold: Bool) {
        if hold { reviewing.insert(id) } else { reviewing.remove(id) }
    }
    /// The latest server state of a waiting purchase, also one about to be booked automatically.
    func inboxCapture(_ id: UUID) -> CloudCapture? { inbox.first { $0.id == id } }
    /// The server card for a label of this iPhone's phone key, if the server knows it.
    func walletCard(token: UUID, label: String) -> CloudWalletCard? {
        let key = Self.cardKey(label)
        return walletCards.first { $0.token_id == token && Self.cardKey($0.card) == key }
    }
    /// The server compares card names ignoring case and repeated spaces.
    static func cardKey(_ name: String) -> String { name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased() }
    /// Sets the card's accounts in other currencies; waiting purchases are routed again.
    func setCardAccounts(_ card: UUID, accounts: [UUID]) async {
        await operation {
            guard let id = self.householdID else { return }
            let _: Int = try await self.rpc("mora_set_wallet_card_accounts", CardAccountsBody(p_household_id: id, p_card_id: card, p_account_ids: accounts))
            try await self.loadWalletCards(id)
            _ = try await self.loadPending(id)
        }
        nextAttempt = .distantPast
        await synchronize(inBackground: true)
    }
    /// Revokes this iPhone's phone key. Purchases waiting on the iPhone stay saved.
    func disableWalletSender() async {
        guard let sender = WalletSender.current() else { return }
        await operation {
            if self.householdID == sender.householdID {
                let _: Bool = try await self.rpc("mora_revoke_phone_token", RevokeAgentBody(p_token_id: sender.tokenID))
            }
            WalletSender.remove()
            if let id = self.householdID { try await self.loadWalletCards(id) }
        }
    }
    func dismissCapture(_ capture: CloudCapture) async {
        dismissing.insert(capture.id); publishPending()
        await operation {
            guard let id = self.householdID else { return }
            let _: Bool = try await self.rpc("mora_resolve_capture", ResolveBody(p_household_id: id, p_capture_id: capture.id,
                p_account_id: capture.account_id, p_amount: capture.amount, p_merchant: capture.merchant, p_dismiss: true))
            _ = try await self.loadPending(id)
        }
        // A failed delete shows the purchase again together with the error.
        dismissing.remove(capture.id); publishPending()
    }
    func review(_ capture: CloudCapture, transaction: Transaction) async -> Bool {
        var saved = false
        await operation {
            guard let id = self.householdID, let store = self.store else { throw CloudAPIError.unauthorized }
            try await self.syncNow()
            let local = try await self.diskLedger()
            let value = try await BackgroundWork.shared.perform {
                var reviewed = transaction
                if reviewed.categoryID == nil && reviewed.kind != .transfer { reviewed.categoryID = local.suggestedCategory(merchant: reviewed.merchant, kind: reviewed.kind) }
                return try WalletReviewDraft.transaction(reviewed, for: capture, in: local)
            }
            let current = self.inbox.first { $0.id == capture.id } ?? capture
            // The server links a new card and commits this review atomically.
            let envelope: CloudEnvelope = try await self.rpc("mora_review_capture",
                ReviewBody(p_household_id: id, p_capture_id: capture.id, p_transaction: value))
            guard envelope.household_id == id else { throw CloudAPIError.invalidResponse }
            try await BackgroundWork.shared.perform { try envelope.snapshot.validate() }
            let url = store.fileURL
            _ = try await BackgroundWork.shared.perform { try LedgerFile.applyCloud(envelope.snapshot, at: url, mergeAgainst: local) }
            try await self.saveCheckpoint(envelope)
            await store.reloadFromDisk()
            if current.awaitsCardLink { try await self.loadWalletCards(id); self.nextAttempt = .distantPast }
            _ = try await self.loadPending(id)
            self.lastSync = Date()
            saved = true
            // The purchase is already committed; collecting history can safely retry later.
            try await self.collectWalletImport()
        }
        if !saved, let error { store?.error = error }
        if saved { store?.showToast(L("Покупка сохранена"), detail: transaction.merchant, undoable: false) }
        return saved
    }

    func pause(_ paused: Bool) async {
        await operation {
            enabled = !paused; settings?.enabled = enabled
            try await persistSettings()
            if !paused { nextAttempt = .distantPast }
        }
    }
    func disconnect() async {
        await operation {
            let account = keychainAccount
            try await BackgroundWork.credentials.perform { try CloudKeychain.delete(account: account) }
            settings?.enabled = false; settings?.householdID = nil; settings?.householdName = ""
            try await persistSettings()
            session = nil; signedIn = false; enabled = false; householdID = nil; householdName = ""
            rejectedCaptures = [:]
            households = []; pending = []; inbox = []; attemptedCaptures = []; processingWallet = false; walletCards = []; agents = []; newAgentURL = nil; invitation = nil; conflict = false; error = nil
        }
    }
}

private enum CloudKeychain {
    static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.mora.finance.cloud", kSecAttrAccount as String: account]
    }
    static func read(account: String) throws -> Data? {
        var q = query(account: account); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw keychainError(status) }
        return result as? Data
    }
    /// The newest session of a user saved under any account of this service.
    static func session(of userID: UUID) -> (session: CloudSession, accounts: [String])? {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.mora.finance.cloud"]
        q[kSecReturnData as String] = true; q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { return nil }
        let found = items.compactMap { item -> (CloudSession, String)? in
            guard let account = item[kSecAttrAccount as String] as? String, let data = item[kSecValueData as String] as? Data,
                  let session = try? JSONDecoder().decode(CloudSession.self, from: data), session.user.id == userID else { return nil }
            return (session, account)
        }
        guard let newest = found.max(by: { $0.0.expires_at < $1.0.expires_at }) else { return nil }
        return (newest.0, found.map(\.1))
    }
    static func write(_ data: Data, account: String) throws {
        let q = query(account: account)
        let updated = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecItemNotFound {
            var item = q; item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw keychainError(status) }
        } else if updated != errSecSuccess { throw keychainError(updated) }
    }
    static func delete(account: String) throws {
        let status = SecItemDelete(query(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
    }
    static func keychainError(_ status: OSStatus) -> LedgerError {
        .invalid("Не удалось сохранить или прочитать сессию в Связке ключей (\(status)). Повторите вход.")
    }
}

/// Identity of the ledger file on disk; atomic writes replace the inode.
private struct LedgerStamp: Equatable, Sendable {
    let modified: Date, size: Int, inode: Int
    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        self.modified = modified
        size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        inode = (attributes[.systemFileNumber] as? NSNumber)?.intValue ?? 0
    }
}

@MainActor private final class BackgroundAssertion {
    var id = UIBackgroundTaskIdentifier.invalid
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id); id = .invalid
    }
}

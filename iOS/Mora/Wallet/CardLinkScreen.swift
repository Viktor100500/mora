import SwiftUI
import FinanceCore

/// A card as the server knows it: an existing card row, or a label of this iPhone's
/// phone key that has not been sent yet (a bank message before its first purchase).
enum CardLinkTarget: Equatable, Sendable {
    case card(UUID)
    case label(token: UUID, name: String)
}

/// Where the purchases of one card label go: a new account, an existing account with
/// optional accounts in other currencies, or the same accounts as a card already set up
/// (Wallet, its notification and the bank's messages name one card differently).
/// Linking routes the card's waiting purchases again; later ones are booked without review.
struct CardLinkScreen: View {
    @EnvironmentObject private var store: FinanceStore
    @EnvironmentObject private var cloud: CloudSync
    let card: String
    let target: CardLinkTarget
    /// The currency of the purchase that brought the card; a new account starts with it.
    let currency: String?
    let onLinked: (UUID) -> Void

    private enum Choice: Hashable { case newAccount, existing, sameCard }
    @State private var choice: Choice
    @State private var main: UUID?
    @State private var created: UUID?
    @State private var others: [UUID]
    @State private var sameAs: UUID?
    @State private var creating = false
    @State private var linking = false

    init(card: String, target: CardLinkTarget, currency: String?, current: CloudWalletCard? = nil, onLinked: @escaping (UUID) -> Void) {
        self.card = card; self.target = target; self.currency = currency; self.onLinked = onLinked
        _choice = State(initialValue: current?.account_id == nil ? .newAccount : .existing)
        _main = State(initialValue: current?.account_id)
        _others = State(initialValue: current?.account_ids ?? [])
    }

    private var accounts: [Account] { store.ledger.accounts.filter { !$0.archived } }
    private var linkedCards: [CloudWalletCard] {
        cloud.walletCards.filter { card in
            guard let account = card.account_id, store.ledger.account(account)?.archived == false else { return false }
            switch target {
            case .card(let id): return card.id != id
            case .label(let token, let name): return card.token_id != token || CloudSync.cardKey(card.card) != CloudSync.cardKey(name)
            }
        }
    }
    private var copied: CloudWalletCard? { linkedCards.first { $0.id == sameAs } }
    /// The main account and the accounts in other currencies the card will get.
    private var resolved: (main: UUID, others: [UUID])? {
        switch choice {
        case .newAccount: return created.map { ($0, CardCurrencyAccounts.valid(others, main: $0, in: accounts)) }
        case .existing: return main.map { ($0, CardCurrencyAccounts.valid(others, main: $0, in: accounts)) }
        case .sameCard:
            guard let copied, let account = copied.account_id else { return nil }
            return (account, CardCurrencyAccounts.valid(copied.account_ids ?? [], main: account, in: accounts))
        }
    }

    var body: some View {
        Form {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(card.isEmpty ? L("Карта без названия") : card).font(.headline)
                        Text(L("Mora запомнит выбор: следующие покупки этой картой будут записываться без проверки."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } icon: { Image(systemName: "creditcard").foregroundStyle(Color.moraGreen) }
            }
            Section(L("Куда записывать покупки")) {
                row(.newAccount, title: L("Создать новый счёт"), icon: "plus.circle")
                if !accounts.isEmpty { row(.existing, title: L("Выбрать существующий счёт"), icon: "wallet.bifold") }
                if !linkedCards.isEmpty { row(.sameCard, title: L("Та же карта, что уже настроена"), icon: "square.on.square") }
            }
            details
            Section {
                Button(action: link) {
                    HStack {
                        Text(L("Привязать карту")).fontWeight(.semibold)
                        Spacer()
                        if linking { ProgressView() }
                    }
                }
                .disabled(resolved == nil || linking)
                if let error = cloud.error { Text(L(error)).font(.caption).foregroundStyle(.red) }
            }
        }
        .disabled(linking)
        .sheet(isPresented: $creating) {
            AccountEditor(account: nil, name: card, currency: currency ?? "") { account in
                created = account.id; others = []
            }
        }
    }

    private func row(_ value: Choice, title: String, icon: String) -> some View {
        Button {
            choice = value
            if value == .sameCard && sameAs == nil { sameAs = linkedCards.first?.id }
            if value == .newAccount && created == nil { creating = true }
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if choice == value { Image(systemName: "checkmark").foregroundStyle(Color.moraGreen) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var details: some View {
        switch choice {
        case .newAccount:
            Section {
                if let account = created.flatMap(store.ledger.account) {
                    LabeledContent(L("Новый счёт"), value: "\(account.name) · \(account.currency)")
                }
                Button(created == nil ? L("Создать счёт…") : L("Создать другой счёт…")) { creating = true }
                if let created { CardCurrencyAccounts(accounts: accounts, main: created, selection: $others) }
            } footer: {
                Text(L("Счёт появится в разделе «Счета». Если банк списывает разные валюты с разных счетов, создайте счёт для каждой валюты и выберите их в «Счета в других валютах»."))
            }
        case .existing:
            Section {
                Picker(L("Основной счёт"), selection: $main) {
                    Text(L("Не выбран")).tag(UUID?.none)
                    ForEach(accounts) { Text("\($0.name) · \($0.currency)").tag(UUID?.some($0.id)) }
                }
                CardCurrencyAccounts(accounts: accounts, main: main, selection: $others)
            } footer: {
                Text(L("С основного счёта списываются покупки в его валюте и в валютах без отдельного счёта; сумма пересчитывается по курсу Visa."))
            }
        case .sameCard:
            Section {
                Picker(L("Карта"), selection: $sameAs) {
                    ForEach(linkedCards) { Text($0.card).tag(UUID?.some($0.id)) }
                }
                if let resolved {
                    ForEach([resolved.main] + resolved.others, id: \.self) { id in
                        if let account = store.ledger.account(id) { LabeledContent(account.currency, value: account.name) }
                    }
                }
            } footer: {
                Text(L("Счета этой карты скопируются: покупка в каждой валюте попадёт на тот же счёт."))
            }
        }
    }

    private func link() {
        guard let resolved else { return }
        linking = true
        Task {
            if await cloud.configureCard(target, account: resolved.main, otherCurrencies: resolved.others) { onLinked(resolved.main) }
            linking = false
        }
    }
}

/// A purchase from the review list. A new card is linked to an account first; then the
/// purchase opens in the transaction form with that account, unless it no longer waits.
struct WalletReviewFlow: View {
    @EnvironmentObject private var store: FinanceStore
    @EnvironmentObject private var cloud: CloudSync
    @Environment(\.dismiss) private var dismiss
    let capture: CloudCapture
    @State private var linked: CloudCapture?

    private var needsLink: Bool { capture.awaitsCardLink && capture.card_id != nil && linked == nil }

    var body: some View {
        Group {
            if needsLink, let card = capture.card_id {
                NavigationStack {
                    CardLinkScreen(card: capture.card ?? "", target: .card(card), currency: currency) { _ in
                        if let fresh = cloud.inboxCapture(capture.id) { linked = fresh }
                        else {
                            store.showToast(L("Карта привязана"), detail: capture.merchant, undoable: false)
                            dismiss()
                        }
                    }
                    .navigationTitle(L("Новая карта"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { dismiss() } label: { Label(L("Отмена"), systemImage: "xmark") }
                        }
                    }
                }
            } else {
                let current = linked ?? capture
                TransactionEditor(walletCapture: current, ledger: store.ledger).id(current.id.uuidString + (linked == nil ? "" : "-linked"))
            }
        }
        // The open purchase is not booked behind the user's back while the form is shown.
        .onAppear { cloud.holdForReview(capture.id, true) }
        .onDisappear { cloud.holdForReview(capture.id, false) }
    }

    private var currency: String? {
        let value = WalletReviewDraft(capture: capture, ledger: store.ledger).currency
        return Locale.isoCurrencyCodeSet.contains(value) ? value : nil
    }
}

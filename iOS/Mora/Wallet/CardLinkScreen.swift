import SwiftUI
import FinanceCore

/// A card as the server knows it: an existing card row, or a label of this iPhone's
/// phone key that has not been sent yet (a bank message before its first purchase).
enum CardLinkTarget: Equatable, Sendable {
    case card(UUID)
    case label(token: UUID, name: String)
}

/// The purchase that asked for the link, shown on top of the link screen so the user
/// still sees what is being linked after creating an account in a sheet.
struct CardLinkPurchase: Equatable {
    var amount: String
    var currency: String
    var merchant: String
    var date: Date
    var source: CaptureAutomation?
    /// The bank message text, when the purchase came from one.
    var text: String = ""
}

/// Where the purchases of one card label in one currency go: a new account or an
/// existing one. Every automation names a card its own way, and a bank can debit each
/// currency from a different account, so each label and currency is linked separately.
/// Linking routes the waiting purchases of that pair; later ones are booked without review.
struct CardLinkScreen: View {
    @EnvironmentObject private var store: FinanceStore
    @EnvironmentObject private var cloud: CloudSync
    let card: String
    let target: CardLinkTarget
    /// The purchase currency this link is for; a new account starts with it.
    let currency: String
    let purchase: CardLinkPurchase?
    let onLinked: (UUID) -> Void

    private enum Choice: Hashable { case newAccount, existing }
    @State private var choice: Choice
    @State private var selected: UUID?
    @State private var created: UUID?
    @State private var creating = false
    @State private var linking = false
    /// The account choice pulses after a tap on "Link" before an account is chosen.
    @State private var blinking = false

    init(card: String, target: CardLinkTarget, currency: String, purchase: CardLinkPurchase? = nil,
         current: UUID? = nil, onLinked: @escaping (UUID) -> Void) {
        self.card = card; self.target = target; self.currency = currency; self.purchase = purchase; self.onLinked = onLinked
        _choice = State(initialValue: current == nil ? .newAccount : .existing)
        _selected = State(initialValue: current)
    }

    private var accounts: [Account] { store.ledger.accounts.filter { !$0.archived } }
    /// Accounts in the purchase currency first: the bank most likely debits one of them.
    private var ordered: [Account] { accounts.filter { $0.currency == currency } + accounts.filter { $0.currency != currency } }
    private var account: UUID? { choice == .newAccount ? created : selected }

    var body: some View {
        Form {
            if let purchase { purchaseSection(purchase) }
            // The card label Mora read with the purchase, in its currency.
            Section(L("Карта покупки")) {
                Label {
                    Text("\(card.isEmpty ? L("Карта без названия") : card) · \(currency)").font(.headline)
                } icon: { Image(systemName: "creditcard").foregroundStyle(Color.moraGreen) }
            }
            Section(L("Куда записывать покупки")) {
                row(.newAccount, title: L("Создать новый счёт"), icon: "plus.circle")
                if !accounts.isEmpty { row(.existing, title: L("Выбрать существующий счёт"), icon: "wallet.bifold") }
            }
            switch choice {
            case .newAccount:
                Section {
                    if let account = created.flatMap(store.ledger.account) {
                        LabeledContent(L("Новый счёт"), value: "\(account.name) · \(account.currency)")
                    }
                    Button(created == nil ? L("Создать счёт…") : L("Создать другой счёт…")) { creating = true }
                        .listRowBackground(choiceBackground)
                }
            case .existing:
                Section {
                    Picker(L("Счёт"), selection: $selected) {
                        Text(L("Не выбран")).tag(UUID?.none)
                        ForEach(ordered) { Text("\($0.name) · \($0.currency)").tag(UUID?.some($0.id)) }
                    }
                    .listRowBackground(choiceBackground)
                } footer: {
                    if let id = selected, let chosen = store.ledger.account(id), chosen.currency != currency {
                        Text(L("Сумма в \(currency) будет пересчитана в \(chosen.currency) по курсу Visa."))
                    }
                }
            }
            Section {
                Button { account == nil ? flash() : link() } label: {
                    HStack(spacing: 8) {
                        if linking { ProgressView() }
                        Text(L("Привязать"))
                    }
                }
                .moraPrimaryRow(ready: account != nil)
                .disabled(linking)
            } footer: {
                if let error = cloud.error { Text(L(error)).foregroundStyle(.red) }
            }
        }
        .disabled(linking)
        .sheet(isPresented: $creating) {
            AccountEditor(account: nil, name: card, currency: currency) { account in created = account.id }
        }
    }

    private func purchaseSection(_ purchase: CardLinkPurchase) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                SourceBadge(purchase.source)
                HStack(alignment: .firstTextBaseline) {
                    Text(purchase.merchant.isEmpty ? L("Без продавца") : purchase.merchant)
                        .font(.headline).lineLimit(2)
                    Spacer(minLength: 8)
                    Text([purchase.amount.isEmpty ? "—" : purchase.amount, purchase.currency].joined(separator: " "))
                        .font(.headline.monospacedDigit())
                }
                Text(purchase.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
                if !purchase.text.isEmpty {
                    Text(purchase.text).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            .padding(.vertical, 2)
        } header: { Text(L("Покупка")) }
    }

    private var choiceBackground: some View { Color.moraCard.overlay(Color.red.opacity(blinking ? 0.24 : 0)) }

    /// Two soft pulses over the account choice.
    private func flash() {
        Task { @MainActor in
            for _ in 0..<2 {
                withAnimation(.easeInOut(duration: 0.18)) { blinking = true }
                try? await Task.sleep(for: .milliseconds(230))
                withAnimation(.easeInOut(duration: 0.3)) { blinking = false }
                try? await Task.sleep(for: .milliseconds(260))
            }
        }
    }

    private func row(_ value: Choice, title: String, icon: String) -> some View {
        Button {
            choice = value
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

    private func link() {
        guard let account else { return }
        linking = true
        Task {
            if await cloud.setRoute(target, currency: currency, account: account) { onLinked(account) }
            linking = false
        }
    }
}

/// A purchase from the review list. A card and currency without an account are linked
/// first; then the purchase opens in the transaction form with that account, unless it
/// no longer waits.
struct WalletReviewFlow: View {
    @EnvironmentObject private var store: FinanceStore
    @EnvironmentObject private var cloud: CloudSync
    @Environment(\.dismiss) private var dismiss
    let capture: CloudCapture
    @State private var linked: CloudCapture?

    /// An unknown currency cannot be linked; the form asks for it and its review links it.
    private var currency: String? {
        let value = WalletReviewDraft(capture: capture, ledger: store.ledger).currency
        return Locale.isoCurrencyCodeSet.contains(value) ? value : nil
    }

    var body: some View {
        Group {
            if let conflict = capture.potential_duplicate {
                WalletDuplicateReview(conflict: conflict)
            } else if capture.awaitsCardLink, linked == nil, let card = capture.card_id, let currency {
                NavigationStack {
                    CardLinkScreen(card: capture.card ?? "", target: .card(card), currency: currency,
                                   purchase: CardLinkPurchase(amount: capture.amount, currency: currency, merchant: capture.merchant,
                                                              date: capture.date, source: CaptureAutomation(server: capture.source))) { _ in
                        if let fresh = cloud.inboxCapture(capture.id) { linked = fresh }
                        else {
                            store.showToast(L("Карта привязана"), detail: capture.merchant, undoable: false)
                            dismiss()
                        }
                    }
                    .navigationTitle(L("Новая карта или валюта"))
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
}

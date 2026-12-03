import Foundation

/// Shared Wallet currency detection, automatic booking and review prefill.
/// A bare dollar symbol is USD; foreign purchases use the regular card conversion.
public struct WalletReviewDraft: Sendable {
    public static let unknownCurrency = "wallet-unknown-currency"
    public let merchant: String
    public let note: String
    public let amount: String
    public let currency: String
    public let date: Date
    public let accountID: UUID?
    public let tags = ["Apple Wallet"]
    /// Wallet sometimes starts the automation before the issuer has priced the purchase
    /// (transit and other deferred authorizations). The review form then offers the last
    /// amount paid at the same merchant; it is never booked automatically.
    public let suggestion: AmountSuggestion?
    public var prefillAmount: String { amount.isEmpty ? suggestion?.amount ?? "" : amount }
    public var prefillCurrency: String {
        amount.isEmpty && currency == Self.unknownCurrency ? suggestion?.currency ?? currency : currency
    }

    public struct AmountSuggestion: Equatable, Sendable {
        public let amount: String
        public let currency: String
        public let date: Date
        public let merchant: String
    }

    public init(capture: CloudCapture, ledger: Ledger, locale: Locale = .current, timeZone: TimeZone = .current) {
        let formatter = DateFormatter()
        formatter.locale = locale; formatter.timeZone = timeZone
        formatter.dateStyle = .medium; formatter.timeStyle = .short
        let rawMerchant = capture.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = BankMessage.normalized(rawMerchant).lowercased()
        let cardKey = BankMessage.normalized(capture.card ?? "").lowercased()
        merchant = key == cardKey || ["transaction", "транзакция"].contains(key) ? "" : rawMerchant
        note = ["Apple Wallet", capture.label, capture.card ?? "",
                    formatter.string(from: capture.date)].filter { !$0.isEmpty }.joined(separator: " · ")
        amount = Money.parse(capture.amount).flatMap { $0 > 0 ? Money.plain($0) : nil } ?? ""
        date = capture.date
        let suggestedAccount = capture.review_account_id ?? capture.account_id
        accountID = ledger.account(suggestedAccount)?.archived == false ? suggestedAccount : nil
        let explicit = capture.currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if Locale.isoCurrencyCodeSet.contains(explicit) { currency = explicit }
        else {
            let raw = capture.amount.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let code = Locale.commonISOCurrencyCodes.first { raw.hasPrefix($0) || raw.hasSuffix($0) }
            currency = code ?? (raw.contains("€") ? "EUR" : raw.contains("₽") ? "RUB" : raw.contains("$") ? "USD" : Self.unknownCurrency)
        }
        suggestion = amount.isEmpty ? Self.lastAmount(merchant: merchant, in: ledger,
            currency: currency == Self.unknownCurrency ? nil : currency) : nil
    }

    /// The most recent expense at the same merchant, in the currency it was actually paid.
    public static func lastAmount(merchant: String, in ledger: Ledger, currency: String? = nil) -> AmountSuggestion? {
        let key = MerchantName.normalized(merchant)
        guard !key.isEmpty else { return nil }
        let match = ledger.transactions
            .filter {
                let originalCurrency = $0.conversion?.originalCurrency ?? ledger.account($0.accountID)?.currency
                return $0.kind == .expense && $0.amount < 0 && MerchantName.normalized($0.merchant) == key
                    && (currency == nil || originalCurrency == currency)
            }
            .max { $0.date < $1.date }
        guard let match else { return nil }
        let original = match.conversion?.originalAmount ?? match.sameCurrencyFee?.originalAmount ?? match.amount
        guard let currency = match.conversion?.originalCurrency ?? ledger.account(match.accountID)?.currency, original != 0 else { return nil }
        return AmountSuggestion(amount: Money.plain(abs(original)), currency: currency, date: match.date, merchant: match.merchant)
    }

    private static func automaticAmount(_ input: String) -> Decimal? {
        guard input.count <= 64 else { return nil }
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Any ISO code: a multi-currency card also pays in RSD, HUF and others.
        let affix = "([$€£¥₽]|[A-Z]{3})"
        let prefixRemoved = value.replacingOccurrences(of: "^" + affix, with: "", options: [.regularExpression, .caseInsensitive])
        if prefixRemoved != value { value = prefixRemoved }
        else { value = value.replacingOccurrences(of: affix + "$", with: "", options: [.regularExpression, .caseInsensitive]) }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ pattern: String) -> Bool { value.range(of: pattern, options: .regularExpression) != nil }
        if matches(#"^[0-9]{1,3}(,[0-9]{3})+\.[0-9]{1,6}$"#) {
            value = value.replacingOccurrences(of: ",", with: "")
        } else if matches(#"^[0-9]{1,3}(\.[0-9]{3})+,[0-9]{1,6}$"#) {
            value = value.replacingOccurrences(of: ".", with: "")
        } else if matches(#"^[0-9]{1,3}([   ][0-9]{3})+([.,][0-9]{1,6})?$"#) {
            value = value.replacingOccurrences(of: "[   ]", with: "", options: .regularExpression)
        }
        guard matches(#"^[0-9]{1,12}([.,][0-9]{1,6})?$"#),
              let amount = Decimal(string: value.replacingOccurrences(of: ",", with: "."), locale: Locale(identifier: "en_US_POSIX")),
              amount > 0, amount <= 999999999999 else { return nil }
        return amount
    }

    /// A complete purchase is booked without review; until that attempt it is still processing,
    /// not waiting for the user.
    public static func canBookAutomatically(_ capture: CloudCapture, in ledger: Ledger) -> Bool {
        guard capture.potential_duplicate == nil else { return false }
        // A new card waits for the user's account choice; it is never guessed. A Wallet
        // notification is booked only through a card the user has linked to an account.
        guard capture.wallet_notification != true || capture.card_linked == true, !capture.awaitsCardLink else { return false }
        let draft = WalletReviewDraft(capture: capture, ledger: ledger)
        return draft.accountID.flatMap(ledger.account) != nil && !draft.merchant.isEmpty
            && automaticAmount(capture.amount) != nil && draft.currency != unknownCurrency
    }

    public static func automaticTransaction(for capture: CloudCapture, in ledger: Ledger,
        fetch: @Sendable (Decimal, String, String, Date) async throws -> CardConversion) async throws -> Transaction? {
        guard capture.potential_duplicate == nil else { return nil }
        let externalID = "wallet:" + capture.id.uuidString.lowercased()
        // A lost booking response must preserve its original quote and fee.
        if let existing = ledger.transactions.first(where: { $0.id == capture.id && $0.externalID == externalID }) {
            return existing
        }
        guard canBookAutomatically(capture, in: ledger) else { return nil }
        let draft = WalletReviewDraft(capture: capture, ledger: ledger)
        guard let accountID = draft.accountID, let account = ledger.account(accountID),
              let amount = automaticAmount(capture.amount) else { return nil }
        var value = Transaction(date: capture.date, merchant: draft.merchant, amount: -amount,
            accountID: accountID, categoryID: ledger.suggestedCategory(merchant: draft.merchant, kind: .expense),
            note: draft.note, tags: draft.tags)
        if draft.currency != account.currency {
            let quote: CardConversion
            do { quote = try await fetch(-amount, draft.currency, account.currency, capture.date) }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                guard let saved = CardConversion.savedVisaConversion(amount: -amount, from: draft.currency,
                    to: account.currency, date: capture.date, transactions: ledger.transactions) else { throw error }
                quote = saved
            }
            let conversion = quote.applyingFee(of: account)
            value.amount = try conversion.convertedAmount()
            value.conversion = conversion
        }
        return try transaction(value, for: capture, in: ledger)
    }

    public static func transaction(_ transaction: Transaction, for capture: CloudCapture, in ledger: Ledger) throws -> Transaction {
        guard ledger.account(transaction.accountID)?.archived == false else {
            throw LedgerError.invalid("Верните счет из архива перед добавлением операций.")
        }
        if let destination = transaction.destinationAccountID, ledger.account(destination)?.archived != false {
            throw LedgerError.invalid("Верните счет из архива перед добавлением операций.")
        }
        var value = transaction
        value.id = capture.id
        value.externalID = "wallet:" + capture.id.uuidString.lowercased()
        if let conversion = value.conversion { value.note = conversion.annotating(value.note) }
        value = try ledger.applyingPurchaseFee(to: value)
        var validation = ledger
        // A retry after a lost response must be allowed to fetch the committed result.
        validation.transactions.removeAll { $0.id == value.id && $0.externalID == value.externalID }
        validation.transactions.append(value)
        try validation.validate()
        return value
    }
}

public extension CloudCaptureConflict {
    /// Preserve already-booked amounts, Visa quotes and fees exactly. Only quote
    /// selected, unbooked options; a failed quote leaves the question unresolved.
    func transactions(keeping id: UUID?, in ledger: Ledger,
        fetch: @Sendable (Decimal, String, String, Date) async throws -> CardConversion) async throws -> [Transaction] {
        let selected = candidates.filter { id == nil || $0.id == id }
        guard !selected.isEmpty else { throw LedgerError.invalid("Выберите счёт") }
        var result: [Transaction] = []
        for candidate in selected where candidate.transaction == nil {
            guard let tx = try await WalletReviewDraft.automaticTransaction(for: candidate.capture, in: ledger, fetch: fetch) else {
                throw LedgerError.invalid("Не удалось подготовить операцию для выбранного счёта.")
            }
            result.append(tx)
        }
        return result
    }
}

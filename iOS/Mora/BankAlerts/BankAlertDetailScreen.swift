import SwiftUI
import FinanceCore

/// A field of a purchase that words of a bank message can fill.
enum MessageField: CaseIterable {
    case amount, currency, merchant, card

    /// The color of the field's dot and of the words it was filled from.
    var color: Color {
        switch self {
        case .amount: .token("green")
        case .currency: .token("blue")
        case .merchant: .token("orange")
        case .card: .token("purple")
        }
    }
}

/// One message: its text, the fields Mora read and, for a new format, the check
/// that teaches Mora the format. A field is filled by choosing it and then tapping
/// words of the text; each word is colored by the field it went to.
struct BankAlertDetailScreen: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var cloud: CloudSync
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var store: FinanceStore
    @State var alert: BankAlert
    /// This iPhone's phone key: bank messages are sent and routed with it.
    @State private var senderToken: UUID?
    @State private var linkingCard = false
    /// Where the same purchase was found again, from the journal.
    var duplicate: String?
    /// The field the next tapped word goes to. It outlives the keyboard focus, so a tap
    /// on a word that hides the keyboard still fills the field that was being edited.
    @State private var target: MessageField?
    @FocusState private var focus: MessageField?
    /// The words each field came from, by word index.
    @State private var marks: [MessageField: ClosedRange<Int>] = [:]
    @State private var working = false
    @State private var result: String?

    private var editable: Bool { !alert.awaitsWalletReviewUpload && (alert.needsUser || (alert.state == .duplicate && !alert.text.isEmpty)) }
    /// Only the format is remembered: the purchase itself already came another way.
    private var learnOnly: Bool { alert.state == .duplicate }
    /// The server card of this message's card label, once the server knows it.
    private var serverCard: CloudWalletCard? { senderToken.flatMap { cloud.walletCard(token: $0, label: alert.card) } }
    /// The purchase currency, upper-cased; the account is chosen for this card and currency.
    private var currency: String { alert.currency.trimmingCharacters(in: .whitespaces).uppercased() }
    /// The account linked to this card label in this currency, if it is still active.
    private var routedAccount: Account? {
        serverCard?.account(for: currency).flatMap { store.ledger.account($0) }.flatMap { $0.archived ? nil : $0 }
    }
    private var routesCard: Bool {
        editable && !learnOnly && senderToken != nil && alert.wallet != true && !alert.income && Locale.isoCurrencyCodeSet.contains(currency)
    }
    /// A purchase of a card without an account would come back as "New card": choose one first.
    private var needsCard: Bool { routesCard && routedAccount == nil }
    private var words: [(text: String, range: Range<String.Index>)] {
        var result: [(String, Range<String.Index>)] = []
        var start: String.Index?
        for index in alert.text.indices {
            if alert.text[index].isWhitespace {
                if let begin = start { result.append((String(alert.text[begin..<index]), begin..<index)); start = nil }
            } else if start == nil { start = index }
        }
        if let begin = start { result.append((String(alert.text[begin...]), begin..<alert.text.endIndex)) }
        return result
    }

    var body: some View {
        Form {
            Section {
                SourceBadge(CaptureAutomation.source(of: alert))
                Label(L(AutomationStatus.bank(alert).text), systemImage: AutomationStatus.bank(alert).icon)
                if let error = alert.lastError { Text(L(error)).font(.caption).foregroundStyle(.secondary) }
                if let result { Text(L(result)).font(.caption).foregroundStyle(.green) }
            }
            if let duplicate {
                Section { Label(duplicate, systemImage: "square.on.square") } header: { Text(L("Дубли")) }
            }
            if !alert.text.isEmpty {
                Section {
                    if editable {
                        WordFlow(words: words.map(\.text), colors: wordColors) { tap($0) }
                    } else {
                        Text(alert.text).font(.callout).textSelection(.enabled)
                    }
                } header: { Text(L(alert.source.isEmpty ? "Текст" : alert.source)) } footer: {
                    if editable {
                        Text(L("Нажмите на поле ниже, затем на слово, чтобы заполнить поле. Сумма — число, валюта — код из трёх букв, продавец — одно или несколько слов подряд, карта — номер карты. Цвет слова показывает, в какое поле оно попало."))
                    }
                }
            }
            Section {
                if editable {
                    amountRow
                    field(.currency, L("Валюта"), placeholder: "USD", text: $alert.currency).textInputAutocapitalization(.characters)
                    field(.merchant, L("Продавец"), placeholder: L("Название в операции"), text: $alert.merchant)
                    field(.card, L("Карта, последние 4 цифры"), placeholder: "1234", text: $alert.cardLast4).keyboardType(.numberPad)
                    Toggle(L("Возврат или зачисление"), isOn: $alert.income)
                } else {
                    LabeledContent(L("Сумма"), value: alert.amount.isEmpty ? "—" : alert.amount)
                    LabeledContent(L("Валюта"), value: alert.currency.isEmpty ? "—" : alert.currency)
                    LabeledContent(L("Продавец"), value: alert.merchant.isEmpty ? "—" : alert.merchant)
                    LabeledContent(L("Карта"), value: alert.card)
                }
            } header: { Text(L("Что прочитала Mora")) } footer: {
                if editable {
                    Text(L("Так будет записана операция: сумма и валюта покупки, продавец — её название, по карте выбирается счёт. Сумма берётся только из текста: иначе формат не узнает её в следующих сообщениях."))
                }
            }
            if routesCard { cardSection }
            if editable {
                Section {
                    Button(action: confirm) {
                        Label(L(learnOnly ? "Запомнить формат" : "Записать и запомнить формат"), systemImage: "checkmark.circle")
                    }
                    .moraPrimaryRow()
                    .disabled(needsCard || alert.parsed == nil || alert.merchant.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text(L("Формат запоминается, только если сумма и продавец взяты из текста сообщения."))
                }
                if !learnOnly {
                    Section {
                        Button(role: .destructive) { Task { await BankAlertDelivery.shared.skip(alert.id); dismiss() } } label: {
                            Label(L("Не учитывать"), systemImage: "minus.circle")
                        }
                    }
                }
            }
            if alert.wallet == true, let capture = cloud.pending.first(where: { $0.event_id == alert.id }) {
                Section {
                    Button { router.open(.walletReview(capture)) } label: {
                        Label(L("Проверьте покупку из уведомления Wallet"), systemImage: "checkmark.circle")
                    }
                }
            } else if alert.awaitsWalletReviewUpload {
                Section {
                    Button {
                        Task {
                            await WalletBackgroundDelivery.run()
                            await cloud.refreshLists()
                            if let current = BankAlertLog.alerts().first(where: { $0.id == alert.id }) { alert = current }
                        }
                    } label: { Label(L("Синхронизировать сейчас"), systemImage: "arrow.clockwise") }
                }
            }
            if !alert.awaitsWalletReviewUpload {
                Section {
                    Button(role: .destructive) { BankAlertLog.remove(alert.id); dismiss() } label: { Label(L("Удалить из журнала"), systemImage: "trash") }
                }
            }
        }
        .wrappingTitle(L(alert.wallet == true ? "Уведомление Wallet" : "Сообщение банка"))
        .disabled(working)
        .task { senderToken = WalletSender.current()?.tokenID }
        .onAppear {
            if marks.isEmpty { marks = initialMarks() }
            // A merchant read across a line break of the message shows on one line.
            if editable, alert.merchant.contains(where: \.isNewline) {
                alert.merchant = alert.merchant.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            }
        }
        .onChange(of: focus) { _, field in if let field { target = field } }
        .navigationDestination(isPresented: $linkingCard) {
            if let token = senderToken {
                CardLinkScreen(card: alert.card, target: serverCard.map { .card($0.id) } ?? .label(token: token, name: alert.card),
                               currency: currency,
                               purchase: CardLinkPurchase(amount: alert.amount, currency: currency, merchant: alert.merchant,
                                                          date: alert.receivedAt, source: CaptureAutomation.source(of: alert), text: alert.text),
                               current: routedAccount?.id) { _ in linkingCard = false }
                .wrappingTitle(L("Счёт карты"))
            }
        }
    }

    /// Which account the purchases of this card label go to, by currency.
    @ViewBuilder private var cardSection: some View {
        Section {
            if let account = routedAccount {
                LabeledContent(L("Счёт"), value: "\(account.name) · \(account.currency)")
                Button(L("Изменить счёт")) { linkingCard = true }
            } else {
                Button(L("Выбрать или создать счёт")) { linkingCard = true }
            }
        } header: { Text("\(alert.card) · \(currency)") } footer: {
            Text(L("Покупки этой картой в \(currency) будут записываться на этот счёт. Для других валют Mora спросит отдельно."))
        }
    }

    /// The amount is never typed: a learned format finds it by the words of the text, so
    /// the row only chooses the field, and a tapped number fills it.
    private var amountRow: some View {
        Button {
            focus = nil
            target = .amount
        } label: {
            LabeledContent {
                Text(alert.amount.isEmpty ? L("Выберите в тексте") : alert.amount)
                    .foregroundStyle(alert.amount.isEmpty ? .secondary : .primary)
            } label: { fieldLabel(.amount, L("Сумма")) }
        }
        .buttonStyle(.plain)
        .listRowBackground(rowBackground(.amount))
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    /// A field with its name always visible: a placeholder alone disappears once the field is filled.
    private func field(_ field: MessageField, _ title: String, placeholder: String, text: Binding<String>) -> some View {
        // Not LabeledContent: there a long merchant scrolled inside one line or pushed the
        // label out. Here the field wraps and the row grows with it.
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            fieldLabel(field, title).fixedSize()
            TextField(placeholder, text: text, axis: .vertical).multilineTextAlignment(.trailing)
                .lineLimit(1...5)
                .focused($focus, equals: field)
        }
        .listRowBackground(rowBackground(field))
        // A long value (the merchant) made iOS draw that row's separator from the cell
        // edge; every field's separator starts at its label.
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    private func fieldLabel(_ field: MessageField, _ title: String) -> some View {
        HStack(spacing: 8) {
            Circle().fill(field.color).frame(width: 8, height: 8)
            Text(title)
        }
        .layoutPriority(1)
    }

    /// The field that takes the next tapped word is tinted with its color.
    private func rowBackground(_ field: MessageField) -> some View {
        Color.moraCard.overlay(target == field ? field.color.opacity(0.16) : .clear)
    }

    private var wordColors: [Int: Color] {
        var colors: [Int: Color] = [:]
        for field in MessageField.allCases { marks[field].map { for index in $0 { colors[index] = field.color } } }
        return colors
    }

    // MARK: Words to fields

    /// A word without the punctuation around it: "RSD." → "RSD".
    private func bare(_ word: String) -> String { word.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }

    /// A tapped word fills the chosen field when it fits it; before a field is chosen a tap does nothing.
    private func tap(_ index: Int) {
        guard let target else { return }
        let all = words
        let word = all[index].text
        switch target {
        case .amount:
            guard let value = BankMessage.number(inWord: word) else { return }
            alert.amount = Money.plain(value)
            marks[.amount] = index...index
            // A symbol in the same word ("$5.45") is its currency.
            if let found = BankMessage.amount(in: word), let code = found.currency { alert.currency = code; marks[.currency] = index...index }
            updateAmountText()
        case .currency:
            let code = bare(word).uppercased()
            guard code.count == 3, Locale.isoCurrencyCodeSet.contains(code) else { return }
            alert.currency = code
            marks[.currency] = index...index
            updateAmountText()
        case .merchant:
            marks[.merchant] = merchantRange(marks[.merchant], tapping: index)
            if let range = marks[.merchant] {
                let text = String(alert.text[all[range.lowerBound].range.lowerBound..<all[range.upperBound].range.upperBound])
                alert.merchantText = text
                // Words of the merchant may span a line break of the message; the name is one line.
                alert.merchant = BankMessage.cleanMerchant(text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression))
            } else {
                alert.merchantText = ""; alert.merchant = ""
            }
        case .card:
            let digits = word.filter(\.isNumber)
            guard digits.count >= 4 else { return }
            alert.cardLast4 = String(digits.suffix(4))
            marks[.card] = index...index
        }
    }

    /// Words of the merchant stay one run of the text, as a learned format needs: a word
    /// outside the run extends it, an end word drops off, a middle word starts over.
    private func merchantRange(_ range: ClosedRange<Int>?, tapping index: Int) -> ClosedRange<Int>? {
        guard let range else { return index...index }
        if !range.contains(index) { return min(range.lowerBound, index)...max(range.upperBound, index) }
        if range.count == 1 { return nil }
        if index == range.lowerBound { return (index + 1)...range.upperBound }
        if index == range.upperBound { return range.lowerBound...(index - 1) }
        return index...index
    }

    /// A learned format stores the amount with its currency as one piece of the text,
    /// "1.639,00 RSD" or "$5.45". It is learned only when the two words stand together.
    private func updateAmountText() {
        guard let amount = marks[.amount] else { alert.amountText = ""; return }
        let all = words
        var range = amount
        if let currency = marks[.currency], abs(currency.lowerBound - amount.lowerBound) <= 1 {
            range = min(range.lowerBound, currency.lowerBound)...max(range.upperBound, currency.upperBound)
        }
        let piece = String(alert.text[all[range.lowerBound].range.lowerBound..<all[range.upperBound].range.upperBound])
        alert.amountText = BankMessage.amount(in: piece)?.text ?? ""
    }

    /// Where Mora read each field, so the words show it before anything is tapped.
    private func initialMarks() -> [MessageField: ClosedRange<Int>] {
        let all = words
        func indices(of piece: String) -> [Int] {
            guard !piece.isEmpty, let found = alert.text.range(of: piece) else { return [] }
            return all.indices.filter { all[$0].range.overlaps(found) }
        }
        var result: [MessageField: ClosedRange<Int>] = [:]
        let amountWords = indices(of: alert.amountText)
        if let index = amountWords.first(where: { BankMessage.number(inWord: all[$0].text) != nil }) { result[.amount] = index...index }
        // The code is in the amount piece, or next to the amount word when only the number was kept.
        let neighbours = result[.amount].map { [$0.lowerBound - 1, $0.lowerBound + 1].filter(all.indices.contains) } ?? []
        let isCurrency = { (index: Int) in !alert.currency.isEmpty && bare(all[index].text).uppercased() == alert.currency.uppercased() }
        if let index = amountWords.first(where: isCurrency) ?? neighbours.first(where: isCurrency)
            ?? amountWords.first(where: { BankMessage.amount(in: all[$0].text)?.currency != nil }) {
            result[.currency] = index...index
        }
        let merchantWords = indices(of: alert.merchantText)
        if let first = merchantWords.first, let last = merchantWords.last { result[.merchant] = first...last }
        if !alert.cardLast4.isEmpty, let index = all.indices.first(where: {
            let digits = all[$0].text.filter(\.isNumber)
            return digits.count >= 4 && digits.hasSuffix(alert.cardLast4) && result[.amount] != $0...$0
        }) { result[.card] = index...index }
        return result
    }

    private func confirm() {
        focus = nil
        working = true
        Task {
            let learned = await BankAlertDelivery.shared.confirm(alert, sending: WalletSender.current() != nil)
            await cloud.refreshLists()
            if learned { dismiss() } else { result = "Покупка отправлена, но формат не запомнен: выберите продавца из текста." }
            working = false
        }
    }
}

/// Words of a message as tappable chips that wrap like text.
private struct WordFlow: View {
    let words: [String]
    /// The color of the field each word went to.
    let colors: [Int: Color]
    let tap: (Int) -> Void

    var body: some View {
        FlowLayout(spacing: 4) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                Text(word).font(.callout)
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(colors[index].map { $0.opacity(0.32) } ?? Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .overlay { colors[index].map { RoundedRectangle(cornerRadius: 5).strokeBorder($0.opacity(0.8), lineWidth: 1) } }
                    .onTapGesture { tap(index) }
            }
        }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [(items: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] = []
        var items: [Int] = [], x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                rows.append((items, y, x - spacing, height)); y += height + spacing
                items = []; x = 0; height = 0
            }
            items.append(index); x += size.width + spacing; height = max(height, size.height)
        }
        if !items.isEmpty { rows.append((items, y, x - spacing, height)) }
        return rows
    }
}

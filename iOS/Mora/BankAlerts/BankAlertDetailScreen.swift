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
    /// The bank fields come from the message. The purchase name is independent.
    @State private var target: MessageField?
    @State private var nameDraft = ""
    @State private var savedName = ""
    @State private var rememberName = true
    @State private var nameLoaded = false
    @State private var saveFailed = false
    /// What is still missing, briefly highlighted after a tap on an unavailable record button.
    @State private var blinking: Set<Missing> = []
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
        editable && !learnOnly && senderToken != nil && alert.wallet != true && Locale.isoCurrencyCodeSet.contains(currency)
    }
    /// A purchase of a card without an account would come back as "New card": choose one
    /// first. A refund or deposit needs the account it goes to as well.
    private var needsCard: Bool { routesCard && routedAccount == nil }

    enum Missing: Hashable { case field(MessageField), account }

    /// What still keeps the message from being recorded, in screen order.
    private var missing: [Missing] {
        var result: [Missing] = []
        if alert.parsed == nil { result.append(.field(.amount)) }
        if !learnOnly && !Locale.isoCurrencyCodeSet.contains(currency) { result.append(.field(.currency)) }
        if alert.merchant.trimmingCharacters(in: .whitespaces).isEmpty { result.append(.field(.merchant)) }
        if needsCard { result.append(.account) }
        return result
    }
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
                        WordFlow(words: words.map(\.text), colors: wordColors, strong: target.flatMap { marks[$0] },
                                 usable: target.map { field in Set(words.indices.filter { fits($0, field) }) }) { tap($0) }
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
                    pickRow(.amount, L("Сумма"), value: alert.amount)
                    pickRow(.currency, L("Валюта"), value: alert.currency) { currencyMenu }
                    pickRow(.merchant, L("Продавец"), value: alert.merchant)
                    if alert.wallet != true { merchantEditor }
                    pickRow(.card, L("Карта, последние 4 цифры"), value: alert.cardLast4)
                } else {
                    LabeledContent(L("Сумма"), value: alert.amount.isEmpty ? "—" : alert.amount)
                    LabeledContent(L("Валюта"), value: alert.currency.isEmpty ? "—" : alert.currency)
                    LabeledContent(L("Продавец"), value: alert.merchant.isEmpty ? "—" : alert.merchant)
                    if let name = alert.customMerchant { LabeledContent(L("В операции"), value: name) }
                    LabeledContent(L("Карта"), value: alert.card)
                }
            } header: { Text(L("Что прочитала Mora")) }
            if !editable && alert.wallet != true && !alert.merchant.isEmpty {
                Section {
                    merchantEditor
                    Button(L(customName == nil && !savedName.isEmpty ? "Вернуть название из сообщения" : "Сохранить для следующих покупок")) {
                        do {
                            try BankMerchantNames.save(customName, for: alert)
                            dismiss()
                        } catch { saveFailed = true }
                    }
                    .disabled((customName ?? "") == savedName)
                } header: { Text(L("Следующие покупки")) }
                footer: { Text(L("Название изменится только для будущих покупок у этого продавца в сообщениях этого банка на этом iPhone.")) }
            }
            if routesCard { cardSection }
            if editable {
                Section {
                    // Always tappable: while something is missing a tap highlights it instead.
                    Button { missing.isEmpty ? confirm() : flash(missing) } label: {
                        Label(L(learnOnly ? "Запомнить формат" : "Записать и запомнить формат"), systemImage: "checkmark.circle")
                    }
                    .moraPrimaryRow(ready: missing.isEmpty)
                    if !learnOnly {
                        Button(role: .destructive) { Task { await BankAlertDelivery.shared.skip(alert.id); dismiss() } } label: {
                            Text(L("Не учитывать")).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderless)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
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
        .alert(L("Не удалось сохранить изменения"), isPresented: $saveFailed) { Button(L("ОК")) {} }
        .task { senderToken = WalletSender.current()?.tokenID }
        .onAppear {
            if marks.isEmpty { marks = initialMarks() }
            // A merchant read across a line break of the message shows on one line.
            if editable, alert.merchant.contains(where: \.isNewline) {
                alert.merchant = alert.merchant.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            }
            if !nameLoaded { loadName(); nameLoaded = true }
        }
        .onChange(of: alert.merchant) { _, _ in loadName() }
        .navigationDestination(isPresented: $linkingCard) {
            if let token = senderToken {
                CardLinkScreen(card: alert.card, target: serverCard.map { .card($0.id) } ?? .label(token: token, name: alert.card),
                               currency: currency,
                               purchase: CardLinkPurchase(amount: alert.amount, currency: currency, merchant: customName ?? alert.merchant,
                                                          date: alert.receivedAt, source: CaptureAutomation.source(of: alert), text: alert.text),
                               current: routedAccount?.id) { _ in linkingCard = false }
                .wrappingTitle(L("Счёт карты"))
            }
        }
    }

    private var customName: String? {
        let name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == alert.merchant ? nil : name
    }

    private func loadName() {
        savedName = BankMerchantNames.name(for: alert) ?? ""
        nameDraft = savedName
        rememberName = true
    }

    private var nameHint: String {
        if !rememberName { return "Только для этой покупки. Сохранённое правило не изменится." }
        if customName == nil && !savedName.isEmpty { return "После сохранения Mora снова будет использовать название из банка." }
        return "Mora запомнит замену для этого продавца и банка на этом iPhone."
    }

    private var merchantEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("Своё название продавца"), systemImage: "pencil").font(.subheadline.weight(.medium))
            TextField(L("Например, YouTube Premium"), text: $nameDraft)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .disabled(alert.merchant.isEmpty)
                .onChange(of: nameDraft) { _, value in
                    if value.unicodeScalars.count > 300 { nameDraft = String(value.unicodeScalars.prefix(300)) }
                }
            if editable {
                if alert.merchant.isEmpty {
                    Text(L("Сначала выберите продавца в тексте банка.")).font(.caption).foregroundStyle(.secondary)
                } else {
                    if !learnOnly {
                        Toggle(L("Запомнить для следующих покупок"), isOn: $rememberName)
                    }
                    Text(L(nameHint)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// Which account the purchases of this card label go to, by currency.
    @ViewBuilder private var cardSection: some View {
        Section {
            if let account = routedAccount {
                LabeledContent(L("Счёт"), value: "\(account.name) · \(account.currency)")
                Button(L("Изменить счёт")) { linkingCard = true }
            } else {
                Button(L("Выбрать или создать счёт")) { linkingCard = true }
                    .listRowBackground(missingBackground(blinking.contains(.account)))
            }
        } header: { Text("\(alert.card) · \(currency)") }
    }

    /// A field of the purchase. Tapping it makes it the one the next word goes to; tapping
    /// it again lets it go. The chosen field shows its name in its color, a hint under it
    /// and its value framed, and words that cannot fill it are dimmed above.
    private func pickRow(_ field: MessageField, _ title: String, value: String,
                         @ViewBuilder accessory: () -> some View = { EmptyView() }) -> some View {
        let active = target == field
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { target = active ? nil : field }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    // The hint stays right under the field name however tall the value
                    // grows. The column is as wide as the name; the hint wraps inside it.
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Circle().fill(field.color).frame(width: 8, height: 8)
                            Text(title).fontWeight(active ? .semibold : .regular).foregroundStyle(active ? field.color : .primary)
                        }
                        .fixedSize()
                        if active {
                            Text(L("Нажмите слово в тексте")).font(.caption).foregroundStyle(field.color)
                                .multilineTextAlignment(.leading)
                                .padding(.leading, 16)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(value.isEmpty ? L("Выберите в тексте") : value)
                        .foregroundStyle(value.isEmpty ? .secondary : .primary)
                        .multilineTextAlignment(.trailing)
                        .padding(.horizontal, active ? 8 : 0).padding(.vertical, active ? 3 : 0)
                        .background(active ? field.color.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .overlay { if active { RoundedRectangle(cornerRadius: 7).strokeBorder(field.color, lineWidth: 1.5) } }
                        .layoutPriority(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .tint(.primary)
            accessory()
        }
        .listRowBackground(missingBackground(blinking.contains(.field(field))))
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    /// The currency is a code from the text or one chosen from the list.
    private var currencyMenu: some View {
        Menu {
            Picker(L("Валюта"), selection: Binding(get: { currency }, set: { chooseCurrency($0) })) {
                ForEach(currencyChoices, id: \.self) { Text($0).tag($0) }
            }
        } label: {
            Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    /// The message's code, the account currencies, then common ones.
    private var currencyChoices: [String] {
        let accounts = store.ledger.accounts.filter { !$0.archived }.map(\.currency)
        let common = ["USD", "EUR", "RSD", "RUB", "GBP", "CHF", "TRY", "GEL", "KZT", "JPY", "CNY"]
        var result: [String] = []
        for code in [currency] + accounts + [Locale.current.currency?.identifier ?? ""] + common
        where Locale.isoCurrencyCodeSet.contains(code) && !result.contains(code) { result.append(code) }
        return result
    }

    private func chooseCurrency(_ code: String) {
        alert.currency = code
        // A code that is a word of the text stays marked there; another one comes from the list only.
        marks[.currency] = words.indices.first { bare(words[$0].text).uppercased() == code }.map { $0...$0 }
        updateAmountText()
    }

    /// A row's background: a soft red pulse while it is what keeps the message from being recorded.
    private func missingBackground(_ on: Bool) -> some View {
        Color.moraCard.overlay(Color.red.opacity(on ? 0.24 : 0))
    }

    /// Two soft pulses over what is missing.
    private func flash(_ items: [Missing]) {
        target = nil
        Task { @MainActor in
            for _ in 0..<2 {
                withAnimation(.easeInOut(duration: 0.18)) { blinking = Set(items) }
                try? await Task.sleep(for: .milliseconds(230))
                withAnimation(.easeInOut(duration: 0.3)) { blinking = [] }
                try? await Task.sleep(for: .milliseconds(260))
            }
        }
    }

    private var wordColors: [Int: Color] {
        var colors: [Int: Color] = [:]
        for field in MessageField.allCases { marks[field].map { for index in $0 { colors[index] = field.color } } }
        return colors
    }

    // MARK: Words to fields

    /// A word without the punctuation around it: "RSD." → "RSD".
    private func bare(_ word: String) -> String { word.trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }

    /// Whether a word can fill a field: a number, a currency code, a card number; any word
    /// can be part of the merchant.
    private func fits(_ index: Int, _ field: MessageField) -> Bool {
        let word = words[index].text
        switch field {
        case .amount: return BankMessage.number(inWord: word) != nil
        case .currency:
            let code = bare(word).uppercased()
            return code.count == 3 && Locale.isoCurrencyCodeSet.contains(code) || BankMessage.amount(in: word)?.currency != nil
        case .merchant: return true
        case .card: return word.filter(\.isNumber).count >= 4
        }
    }

    /// A tapped word fills the chosen field when it fits it; before a field is chosen a tap does nothing.
    private func tap(_ index: Int) {
        guard let target, fits(index, target) else { return }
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
            var code = bare(word).uppercased()
            if !(code.count == 3 && Locale.isoCurrencyCodeSet.contains(code)), let symbol = BankMessage.amount(in: word)?.currency { code = symbol }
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
        target = nil
        working = true
        alert.customMerchant = customName
        Task {
            defer { working = false }
            do {
                let updateRule = rememberName && (customName ?? "") != savedName
                let learned = try await BankAlertDelivery.shared.confirm(alert, rememberName: updateRule)
                await cloud.refreshLists()
                if learned { dismiss() } else { result = "Покупка отправлена, но формат не запомнен: выберите продавца из текста." }
            } catch { saveFailed = true }
        }
    }
}

/// Words of a message as tappable chips that wrap like text.
private struct WordFlow: View {
    let words: [String]
    /// The color of the field each word went to.
    let colors: [Int: Color]
    /// The words of the field being filled, drawn stronger.
    let strong: ClosedRange<Int>?
    /// Words that can fill the field being filled; the others are dimmed. Nil while no field is chosen.
    let usable: Set<Int>?
    let tap: (Int) -> Void

    var body: some View {
        FlowLayout(spacing: 4) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                let isStrong = strong?.contains(index) == true
                Text(word).font(.callout)
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(colors[index].map { $0.opacity(isStrong ? 0.5 : 0.28) } ?? Color.secondary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 5))
                    .overlay { colors[index].map { RoundedRectangle(cornerRadius: 5).strokeBorder($0.opacity(isStrong ? 1 : 0.7), lineWidth: isStrong ? 1.5 : 1) } }
                    .opacity(usable.map { $0.contains(index) ? 1 : 0.3 } ?? 1)
                    .animation(.easeOut(duration: 0.2), value: usable)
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

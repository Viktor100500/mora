import SwiftUI
import Charts
import FinanceCore

struct DashboardView: View {
    @EnvironmentObject var store: FinanceStore
    var month: Date
    @Binding var page: Page
    @Binding var sheet: EditorSheet?
    @State private var trendDetail: TrendDetail = .months
    @State private var trendResetID = 0
    @State private var trendPreparation: Task<Void, Never>?
    @State private var trendPlotInset: CGFloat = 0
    private var ledger: Ledger { store.ledger }
    private var currency: String { ledger.preferences.baseCurrency }

    var body: some View {
        let summary = store.reportSummary(in: month)
        VStack(spacing: CardLayout.spacing) {
            if ledger.accounts.isEmpty {
                Card { EmptyState(icon: "wallet.bifold", title: L("Нет счетов"), text: L("Добавьте счет и начальный остаток. Для импорта истории укажите остаток перед первой операцией."), button: L("Добавить счет")) { sheet = .account(nil) } }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: CardLayout.spacing), count: 4), spacing: CardLayout.spacing) {
                MetricCard(title: L("Общий капитал"), value: DisplayMoney.string(store.reportNetWorth, currency: currency), icon: "wallet.bifold", note: L("На сегодня · активные счета"), color: "green")
                MetricCard(title: L("Доходы"), value: DisplayMoney.string(summary.income, currency: currency), icon: "arrow.down.left", note: L("За выбранный месяц"), color: "green")
                MetricCard(title: L("Расходы"), value: DisplayMoney.string(summary.expense, currency: currency), icon: "arrow.up.right", note: L("Без переводов между счетами"), color: "orange")
                MetricCard(title: L("Разница"), value: DisplayMoney.string(summary.net, currency: currency), icon: "equal", note: L("Доходы минус расходы"), color: summary.net >= 0 ? "green" : "red")
            }
            flowCharts
            Card {
                VStack(alignment: .leading, spacing: 18) {
                    HStack { SectionHeading(title: L("Последние операции")); Spacer(); Button(L("Все операции →")) { page = .transactions }.buttonStyle(.plain).font(.body).foregroundStyle(Color.moraGreen) }
                    let rows = store.reportRecentTransactions(in: month)
                    if rows.isEmpty { Text(L("В этом месяце нет операций")).foregroundStyle(.secondary).padding(.vertical, 28) }
                    ForEach(rows) { transaction in
                        TransactionRow(transaction: transaction, ledger: ledger).contentShape(Rectangle()).onTapGesture { sheet = .transaction(transaction) }
                        if transaction.id != rows.last?.id { Divider().opacity(0.55) }
                    }
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 16) {
                    SectionHeading(title: L("Сводка за месяц"))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 20, alignment: .topLeading)], alignment: .leading, spacing: 16) {
                        ForEach(Array(store.reportInsights(in: month).prefix(3).enumerated()), id: \.offset) { _, text in
                            FinancialText(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            if ledger.preferences.showRecurring {
                Card {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack { SectionHeading(title: L("Ближайший платеж")); Spacer(); Button(L("Все платежи →")) { page = .recurring }.buttonStyle(.plain).font(.caption).foregroundStyle(Color.moraGreen) }
                        if let payment = ledger.recurring.filter({ $0.active && ledger.account($0.accountID)?.archived == false }).sorted(by: { $0.nextDate < $1.nextDate }).first {
                            HStack {
                                VStack(alignment: .leading, spacing: 5) { Text(payment.name).font(.callout.weight(.medium)); Text(payment.nextDate.formatted(.dateTime.day().month(.wide).locale(L10n.locale))).font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                FinancialText(DisplayMoney.string(payment.amount, currency: ledger.account(payment.accountID)?.currency ?? currency)).font(.system(size: 17, weight: .semibold))
                            }
                        } else { Text(L("Регулярных платежей нет")).font(.callout).foregroundStyle(.secondary) }
                    }
                }
            }
            if ledger.preferences.showBudgets && !ledger.budgets.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack { SectionHeading(title: L("Бюджеты")); Spacer(); Button(L("Все бюджеты →")) { page = .budgets }.buttonStyle(.plain).font(.caption).foregroundStyle(Color.moraGreen) }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 20)], spacing: 20) {
                            ForEach(Array(ledger.budgets.prefix(3))) { budget in BudgetMini(budget: budget, ledger: ledger, month: month) }
                        }
                    }
                }
            }
        }
        .modifier(CategoryRingTooltipLayer())
        .onDisappear { trendPreparation?.cancel() }
        .onChange(of: month) { _, _ in trendPreparation?.cancel() }
    }

    private var flowCharts: some View {
        BalancedColumns {
            Card(fillsHeight: true) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack { SectionHeading(title: L("Денежный поток"), subtitle: L("Доходы и расходы")); Spacer(); IconTile(icon: "chart.xyaxis.line", color: "green", size: 29) }
                    TrendDetailPicker(selection: trendSelection, onReselect: { trendResetID &+= 1 })
                    TrendChart(ledger: ledger, month: month, cachedTrend: store.reportTrend(ending: month, detail: trendDetail), detail: trendDetail, timeline: store.reportCashFlow(in: month, detail: trendDetail), resetID: trendResetID).frame(minHeight: 250, maxHeight: .infinity)
                        .onPreferenceChange(ChartPlotInsetKey.self) { if abs(trendPlotInset - $0) > 0.5 { trendPlotInset = $0 } }
                    HStack(spacing: 18) { ChartLegend(color: .moraGreen, title: L("Доходы")); ChartLegend(color: .token("orange"), title: L("Расходы")); Spacer(); Text(currency).font(.caption).foregroundStyle(.secondary) }.padding(.leading, trendPlotInset)
                }
            }
            Card(fillsHeight: true) { CategoryChart(ledger: ledger, month: month, cachedTotals: store.reportCategories(in: month), cachedExpense: store.reportSummary(in: month).expense, openAnalytics: { page = .analytics }) }
        }
    }

    private var trendSelection: Binding<TrendDetail> {
        Binding(get: { trendDetail }, set: { selectTrend($0) })
    }

    private func selectTrend(_ detail: TrendDetail) {
        trendPreparation?.cancel()
        let requestedMonth = month
        trendPreparation = Task { @MainActor in
            await store.prepareTrendForPresentation(in: requestedMonth, detail: detail)
            guard !Task.isCancelled, requestedMonth == month else { return }
            AppMotion.update { trendDetail = detail }
        }
    }
}

/// Measures both cards at their actual widths, then gives them the same height.
/// The category column grows with the window instead of staying at 310 points.
struct BalancedColumns: Layout {
    var spacing: CGFloat = CardLayout.spacing
    private func widths(_ width: CGFloat) -> [CGFloat] {
        let secondary = min(400, max(280, (width - spacing) / 3))
        return [max(0, width - spacing - secondary), secondary]
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 1040
        let widths = widths(width)
        let height = zip(subviews, widths).map { $0.sizeThatFits(.init(width: $1, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = widths(bounds.width)
        var x = bounds.minX
        for (view, width) in zip(subviews, widths) {
            view.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading, proposal: .init(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

struct MetricCard: View {
    var title: String; var value: String; var icon: String; var note: String; var color: String
    var body: some View {
        Card(padding: 18) {
            VStack(alignment: .leading, spacing: 16) {
                HStack { Text(title).font(.system(size: 12)).foregroundStyle(.secondary); Spacer(minLength: 4); IconTile(icon: icon, color: color, size: 29) }
                FinancialText(value).font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
                Text(note).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).frame(minHeight: 25, alignment: .topLeading)
            }
        }
    }
}

struct ChartLegend: View {
    var color: Color; var title: String
    var body: some View { HStack(spacing: 6) { Circle().fill(color).frame(width: 7, height: 7); Text(title).font(.caption).foregroundStyle(.secondary) } }
}


struct CategoryChart: View {
    var ledger: Ledger; var month: Date
    var cachedTotals: [CategoryTotal]
    var cachedExpense: Decimal
    var openAnalytics: (() -> Void)? = nil
    var subtitle: String? = L("За выбранный месяц")
    var body: some View {
        let totals = cachedTotals
        let expense = cachedExpense
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                SectionHeading(title: L("Расходы по категориям"), subtitle: subtitle)
                if let openAnalytics {
                    Spacer(minLength: 8)
                    Button(L("Вся аналитика →"), action: openAnalytics)
                        .buttonStyle(.plain).font(.body).foregroundStyle(Color.moraGreen).fixedSize()
                }
            }
            if totals.isEmpty { EmptyState(icon: "chart.pie", title: L("Пока нет расходов"), text: L("Диаграмма появится после первой операции")) }
            else {
                CategoryRingChart(totals: totals, expense: expense, currency: ledger.preferences.baseCurrency).frame(height: 180)
                ForEach(Array(totals.prefix(5))) { total in
                    HStack(spacing: 7) {
                        Circle().fill(Color.token(total.color)).frame(width: 7, height: 7)
                            .padding(3).background(Color.primary.opacity(0.10), in: Circle())
                        Text(total.name).font(.system(size: 11)).lineLimit(1)
                        Spacer(minLength: 4)
                        FinancialText(DisplayMoney.string(total.amount, currency: ledger.preferences.baseCurrency)).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                        Text("\(Int((expense > 0 ? (total.amount / expense).double : 0) * 100))%").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).fixedSize()
                    }
                }
            }
        }
    }
}

struct TransactionRow: View {
    @EnvironmentObject private var categorizer: MerchantCategorizer
    var transaction: Transaction
    private let category: Category?
    private let account: Account?
    private let destinationName: String
    private let historyAccount: Account?
    var merchantLines: Int? = 1
    var showsNote = false
    init(transaction: Transaction, ledger: Ledger, merchantLines: Int? = 1, showsNote: Bool = false, historyAccount: Account? = nil) {
        self.historyAccount = historyAccount
        self.transaction = transaction
        category = ledger.category(transaction.categoryID)
        account = ledger.account(transaction.accountID)
        destinationName = transaction.destinationAccountID.flatMap { ledger.account($0)?.name } ?? ""
        self.merchantLines = merchantLines
        self.showsNote = showsNote
    }
    private var rowAmount: String {
        let amount = historyAccount.flatMap { transaction.amount(on: $0.id) } ?? transaction.amount
        let prefix = (historyAccount != nil ? amount > 0 : transaction.kind == .income) ? "+" : ""
        return prefix + DisplayMoney.string(amount, currency: historyAccount?.currency ?? account?.currency ?? "RUB")
    }

    private var dateText: String {
        let style = Date.FormatStyle.dateTime.day().month(.abbreviated).hour().minute().locale(L10n.locale)
        return transaction.date.formatted(historyAccount == nil ? style : style.year())
    }

    var body: some View {
        HStack(spacing: 12) {
            IconTile(icon: transaction.kind == .transfer ? "arrow.left.arrow.right" : category?.icon ?? "tag", color: category?.color ?? (transaction.kind == .income ? "green" : "gray"), size: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(transaction.merchant).contentTransition(.opacity).font(.system(size: 13, weight: .medium)).lineLimit(merchantLines).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if transaction.categoryID == nil && categorizer.pendingTransactionIDs.contains(transaction.id) {
                        TransactionCategoryProgress()
                    } else {
                        HStack(spacing: 5) {
                            Text(transaction.kind == .transfer ? L("Перевод") : category?.name ?? L("Без категории")).contentTransition(.opacity)
                            Text("·")
                            Text(account?.name ?? "")
                            if let removed = transaction.removedTransferAccountName { Text(L("· удаленный счет: \(removed)")) }
                            else if transaction.kind == .transfer { Text("→ \(destinationName)") }
                        }
                    }
                }.font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                if let conversion = transaction.conversion {
                    FinancialText("\(DisplayMoney.string(abs(conversion.originalAmount), currency: conversion.originalCurrency)) · Visa \(Money.plain(conversion.rate))\(conversion.feePercent == 0 ? "" : " + " + Money.plain(conversion.feePercent) + "%")").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                if let fee = transaction.sameCurrencyFee {
                    let original = DisplayMoney.string(abs(fee.originalAmount), currency: account?.currency ?? "RUB")
                    FinancialText(L("Покупка: \(original) · комиссия \(Money.plain(fee.percent))%"))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                if showsNote, !transaction.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(transaction.note).contentTransition(.opacity).font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 4) {
                FinancialText(rowAmount).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(transaction.kind == .income ? Color.moraGreen : .primary).monospacedDigit()
                Text(dateText).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: true, vertical: false)
        }.padding(.vertical, 3).smoothUpdates(value: transaction)
    }
}

struct BudgetMini: View {
    @EnvironmentObject private var store: FinanceStore
    var budget: Budget; var ledger: Ledger; var month: Date
    var body: some View {
        let spent = store.reportSpending(category: budget.categoryID, in: month)
        let c = ledger.category(budget.categoryID)
        VStack(alignment: .leading, spacing: 12) {
            HStack { IconTile(icon: c?.icon ?? "tag", color: c?.color ?? "green", size: 28); Text(c?.name ?? "").font(.system(size: 12, weight: .medium)); Spacer() }
            Meter(progress: (spent / budget.limit).double, color: spent > budget.limit ? .token("red") : .token(c?.color ?? "green"))
            HStack(alignment: .firstTextBaseline) { FinancialText(DisplayMoney.string(spent, currency: ledger.preferences.baseCurrency)).font(.system(size: 14, weight: .semibold, design: .rounded)); Spacer(); FinancialText(L("из \(DisplayMoney.string(budget.limit, currency: ledger.preferences.baseCurrency))")).font(.system(size: 10)).foregroundStyle(.secondary) }
        }
    }
}

struct AnalyticsView: View {
    @EnvironmentObject var store: FinanceStore
    var month: Date
    @State private var daySelection = CalendarDaySelection()
    @State private var pendingDays: CalendarDaySelection?
    @State private var analysisPreparation: Task<Void, Never>?
    @State private var incomePlotInset: CGFloat = 0
    @State private var trendDetail: TrendDetail = .months
    @State private var chartResetID = 0
    private var ledger: Ledger { store.ledger }
    private var periodDescription: String {
        let monthTitle = month.formatted(.dateTime.month(.wide).year().locale(L10n.locale))
        switch trendDetail {
        case .months, .weeks, .days: return monthTitle
        case .selectedDates:
            return daySelection.days.isEmpty ? L("Выберите дни в календаре расходов") : daySelection.dayList + " · " + monthTitle
        }
    }
    var body: some View {
        let report = store.reportAnalytics(in: month, detail: trendDetail, selectedDays: daySelection.days)
        VStack(spacing: CardLayout.spacing) {
            calendarCard
            Card {
                VStack(alignment: .leading, spacing: 14) {
                    SectionHeading(title: L("Период анализа"), subtitle: periodDescription)
                    TrendDetailPicker(selection: detailSelection, includesSelectedDates: true, onReselect: { chartResetID &+= 1 })
                }
            }
            BalancedColumns {
                Card(fillsHeight: true) {
                    VStack(alignment: .leading, spacing: 22) {
                        SectionHeading(title: L("Доходы и расходы"), subtitle: ledger.preferences.baseCurrency)
                        if trendDetail == .selectedDates && daySelection.days.isEmpty {
                            Text(L("Выберите дни в календаре расходов")).font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).frame(height: 250)
                        } else {
                            if let timeline = store.reportCashFlow(in: month, detail: trendDetail, historyMonths: 12, includeCategories: true) {
                                IncomeExpenseChart(timeline: timeline, selectedTrend: report.trend, currency: ledger.preferences.baseCurrency, resetID: chartResetID)
                                    .frame(height: 250)
                                    .onPreferenceChange(ChartPlotInsetKey.self) { incomePlotInset = $0 }
                            } else { ProgressView().frame(height: 250).frame(maxWidth: .infinity) }
                        }
                        HStack(spacing: 16) {
                            ChartLegend(color: .moraGreen, title: L("Доходы"))
                            HStack(spacing: 5) {
                                Circle().fill(AngularGradient(colors: ledger.categories.filter { $0.kind == .expense }.prefix(5).map { Color.token($0.color) } + [.secondary], center: .center)).frame(width: 8, height: 8)
                                Text(L("Расходы по категориям")).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.leading, incomePlotInset)
                    }
                }
                Card(fillsHeight: true) { CategoryChart(ledger: ledger, month: month, cachedTotals: report.categories, cachedExpense: report.summary.expense, subtitle: periodDescription) }
            }
            Card {
                VStack(alignment: .leading, spacing: 18) {
                    SectionHeading(title: L("Расходы по категориям"), subtitle: periodDescription)
                    if report.categories.isEmpty { Text(trendDetail == .selectedDates && daySelection.days.isEmpty ? L("Выберите дни в календаре расходов") : L("Пока нет расходов")).foregroundStyle(.secondary) }
                    ForEach(report.categories) { total in HStack { IconTile(icon: total.icon, color: total.color, size: 30); Text(total.name).font(.callout); Spacer(); Meter(progress: (total.amount / max(report.summary.expense, 1)).double, color: .token(total.color)).frame(width: 180); FinancialText(DisplayMoney.string(total.amount, currency: ledger.preferences.baseCurrency)).font(.callout.monospacedDigit()).frame(width: 140, alignment: .trailing) } }
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 18) {
                    SectionHeading(title: L("Операции за выбранные даты"), subtitle: daySelection.days.isEmpty ? nil : daySelection.dayList + " · " + month.formatted(.dateTime.month(.wide).year().locale(L10n.locale)))
                    if daySelection.days.isEmpty {
                        Text(L("Выберите дни в календаре расходов")).foregroundStyle(.secondary)
                    } else {
                        let rows = store.reportTransactions(in: month).filter { daySelection.days.contains(Calendar.current.component(.day, from: $0.date)) }.sorted { $0.date > $1.date }
                        if rows.isEmpty { Text(L("Операций нет")).foregroundStyle(.secondary) }
                        ForEach(rows) { row in
                            TransactionRow(transaction: row, ledger: ledger)
                            if row.id != rows.last?.id { Divider().opacity(0.55) }
                        }
                    }
                }
            }
        }
        .modifier(CategoryRingTooltipLayer())
        .onDisappear { analysisPreparation?.cancel() }
        .onChange(of: Dates.month(month)) { _, _ in
            analysisPreparation?.cancel(); pendingDays = nil
            AppMotion.update { daySelection = CalendarDaySelection() }
        }
    }

    private var detailSelection: Binding<TrendDetail> {
        Binding(get: { trendDetail }, set: { selectAnalysis($0, days: pendingDays ?? daySelection) })
    }

    private var calendarCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 20) {
                SectionHeading(title: L("Календарь расходов"), subtitle: L("Ctrl/⌘ — отдельные дни · Shift — диапазон"))
                let first = Calendar.current.component(.weekday, from: Dates.month(month))
                let padding = (first + 5) % 7
                let days = Calendar.current.range(of: .day, in: .month, for: month)!.count
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 7), spacing: 8) {
                    ForEach([L("ПН"), L("ВТ"), L("СР"), L("ЧТ"), L("ПТ"), L("СБ"), L("ВС")], id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity) }
                    ForEach(-padding..<0, id: \.self) { _ in Color.clear.frame(height: 62) }
                    ForEach(1...days, id: \.self) { day in
                        let rows = store.reportTransactions(in: month).filter { Calendar.current.component(.day, from: $0.date) == day }
                        let expense = rows.filter { $0.kind == .expense }.reduce(Decimal(0)) { $0 - (ledger.value($1) ?? 0) }
                        let selected = daySelection.days.contains(day)
                        VStack(alignment: .leading, spacing: 7) { Text("\(day)").font(.system(size: 11, weight: .medium)); FinancialText(expense > 0 ? DisplayMoney.string(expense, currency: ledger.preferences.baseCurrency) : "—").font(.system(size: 10)).lineLimit(1).minimumScaleFactor(0.5).foregroundStyle(.secondary) }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10).frame(height: 62)
                            .background(Color.moraGreen.opacity(selected ? 0.18 : expense > 0 ? 0.06 : 0.025))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.moraGreen : .clear))
                            .accessibilityHidden(true)
                            .overlay {
                                CalendarDayHitTarget(label: "\(day) · \(month.formatted(.dateTime.month(.wide).year().locale(L10n.locale))) · \(DisplayMoney.string(expense, currency: ledger.preferences.baseCurrency))", selected: selected) { modifiers in
                                    var days = pendingDays ?? daySelection
                                    days.select(day, extending: modifiers.contains(.shift), additive: !modifiers.intersection([.control, .command]).isEmpty)
                                    selectAnalysis(.selectedDates, days: days)
                                }
                            }
                    }
                }
            }
        }
    }

    private func selectAnalysis(_ detail: TrendDetail, days: CalendarDaySelection) {
        analysisPreparation?.cancel(); pendingDays = days
        let requestedMonth = month
        analysisPreparation = Task { @MainActor in
            await store.prepareAnalyticsForPresentation(in: requestedMonth, detail: detail, selectedDays: days.days)
            guard !Task.isCancelled, requestedMonth == month else { return }
            AppMotion.update { daySelection = days; trendDetail = detail; pendingDays = nil }
        }
    }

}

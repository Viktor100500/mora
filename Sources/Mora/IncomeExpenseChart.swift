import SwiftUI
import Charts
import FinanceCore

struct ChartPlotInsetKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct AnalyticsPlotWidthKey: PreferenceKey {
    static var defaultValue: CGFloat { 600 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct IncomeExpenseChart: View {
    let timeline: CashFlowTimeline
    let selectedTrend: [MonthTotal]
    let currency: String
    var resetID = 0

    private struct Scope: Hashable {
        let month: Date
        let detail: TrendDetail
        let reset: Int
    }

    var body: some View {
        IncomeExpenseChartContent(data: timeline, selectedTrend: selectedTrend, currency: currency)
            .id(Scope(month: timeline.month, detail: timeline.detail, reset: resetID))
    }
}

private struct IncomeExpenseChartContent: View {
    let data: CashFlowTimeline
    let selectedTrend: [MonthTotal]
    let currency: String
    @State private var scrollStart: Date
    @State private var selectedDate: Date?
    @State private var plotWidth: CGFloat = 600
    @State private var displayedScale: CashFlowScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(data: CashFlowTimeline, selectedTrend: [MonthTotal], currency: String) {
        self.data = data; self.selectedTrend = selectedTrend; self.currency = currency
        _scrollStart = State(initialValue: data.initialStart)
        _displayedScale = State(initialValue: CashFlowScale(buckets: data.detail == .selectedDates ? selectedTrend : data.visibleBuckets(from: data.initialStart)))
    }

    private var detail: TrendDetail { data.detail }
    private var items: [MonthTotal] { detail == .selectedDates ? selectedTrend : data.plotBuckets(from: scrollStart) }
    private var selection: MonthTotal? { items.first { $0.date == selectedDate } }
    private var barWidth: CGFloat {
        let count = detail == .selectedDates ? items.count : max(1, data.visibleBuckets(from: data.initialStart).count)
        return max(2, min(32, plotWidth / CGFloat(max(1, count)) * 0.32))
    }
    private var visibleItems: [MonthTotal] {
        guard detail != .selectedDates else { return items }
        let margin = data.visibleDuration * Double(barWidth * 1.1 / max(1, plotWidth))
        let lower = scrollStart.addingTimeInterval(-margin)
        let upper = scrollStart.addingTimeInterval(data.visibleDuration + margin)
        return items.filter { lower <= data.barCenter(for: $0.date) && data.barCenter(for: $0.date) < upper }
    }
    private var targetScale: CashFlowScale { CashFlowScale(buckets: visibleItems) }
    private var axisItems: [MonthTotal] {
        let visible = items.filter {
            let center = data.barCenter(for: $0.date)
            return center >= scrollStart && center < scrollStart.addingTimeInterval(data.visibleDuration)
        }
        let step = detail == .days ? max(1, (visible.count + 7) / 8) : 1
        return visible.enumerated().compactMap { $0.offset.isMultiple(of: step) ? $0.element : nil }
    }

    var body: some View {
        Group {
            if detail == .selectedDates { selectedDatesChart }
            else { scrollingChart }
        }
        .chartLegend(.hidden)
        .modifier(CashFlowScaleModifier(scale: displayedScale))
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [4, 4]))
                AxisValueLabel {
                    if let amount = value.as(Double.self) {
                        FinancialText(amount.formatted(.number.notation(.compactName)))
                            .font(.system(size: 9)).frame(width: 38, alignment: .trailing)
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) { tooltip }
        .onPreferenceChange(AnalyticsPlotWidthKey.self) { if abs($0 - plotWidth) > 0.5 { plotWidth = $0 } }
        .onChange(of: scrollStart) { _, _ in selectedDate = nil }
        .onChange(of: targetScale) { _, scale in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) { displayedScale = scale }
        }
        .accessibilityLabel(L("Доходы и расходы") + " · " + detail.title)
        .financialChart()
    }

    private var chart: some View {
        Chart {
            ForEach(items) { item in
                if detail == .selectedDates { marks(for: item, x: detail.axisLabel(item.date)) }
                else { marks(for: item, x: data.barCenter(for: item.date)) }
            }
            if let selection {
                if detail == .selectedDates {
                    RuleMark(x: .value(L("Период"), detail.axisLabel(selection.date)))
                        .foregroundStyle(.secondary.opacity(0.4)).accessibilityHidden(true)
                } else {
                    RuleMark(x: .value(L("Период"), data.barCenter(for: selection.date)))
                        .foregroundStyle(.secondary.opacity(0.4)).accessibilityHidden(true)
                }
            }
        }
    }

    private func width(for item: MonthTotal) -> CGFloat {
        guard detail != .selectedDates else { return barWidth }
        let duration = data.barCenter(for: item.date).timeIntervalSince(item.date) * 2
        return max(1, min(barWidth, CGFloat(duration / data.visibleDuration) * plotWidth * 0.32))
    }

    @ChartContentBuilder private func marks<X: Plottable>(for item: MonthTotal, x: X) -> some ChartContent {
        let width = width(for: item)
        BarMark(x: .value(L("Период"), x), yStart: .value(L("Сумма"), 0), yEnd: .value(L("Сумма"), item.income.double), width: .fixed(width))
            .offset(x: -width * 0.6)
            .foregroundStyle(Color.moraGreen).cornerRadius(2)
            .accessibilityLabel(periodLabel(item.date) + " · " + L("Доходы"))
            .accessibilityValue(DisplayMoney.string(item.income, currency: currency))
        ForEach(data.expenseSegments(for: item.date)) { segment in
            BarMark(x: .value(L("Период"), x), yStart: .value(L("Сумма"), segment.lower.double), yEnd: .value(L("Сумма"), segment.upper.double), width: .fixed(width))
                .offset(x: width * 0.6)
                .foregroundStyle(Color.token(segment.slice.color))
                .accessibilityLabel(periodLabel(item.date) + " · " + L(segment.slice.name))
                .accessibilityValue(DisplayMoney.string(segment.slice.amount, currency: currency))
        }
    }

    private var scrollingChart: some View {
        chart
            .chartXScale(domain: data.domain)
            .chartScrollableAxes(.horizontal)
            .chartXVisibleDomain(length: data.visibleDuration)
            .chartScrollPosition(x: $scrollStart)
            .chartXAxis {
                AxisMarks(values: axisItems.map { data.barCenter(for: $0.date) }) { value in
                    AxisGridLine()
                    AxisValueLabel(collisionResolution: .greedy(minimumSpacing: 10)) {
                        if let center = value.as(Date.self), let item = axisItems.first(where: { abs(data.barCenter(for: $0.date).timeIntervalSince(center)) < 1 }) {
                            Text(detail.axisLabel(item.date)).font(.system(size: 10)).fixedSize()
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let container = proxy.plotContainerFrame, let plot = proxy.plotFrame {
                        let frame = geometry[container], plotFrame = geometry[plot]
                        CashFlowInteractionLayer(onHover: { point in
                            let date = point.flatMap { proxy.value(atX: $0.x + frame.minX - plotFrame.minX, as: Date.self) }
                            selectedDate = date.flatMap { date in
                                visibleItems.min { abs(data.barCenter(for: $0.date).timeIntervalSince(date)) < abs(data.barCenter(for: $1.date).timeIntervalSince(date)) }?.date
                            }
                        }, onScroll: { delta in
                            selectedDate = nil
                            scrollStart = data.scrolledStart(from: scrollStart, horizontalDelta: Double(delta), width: Double(frame.width))
                        })
                        .frame(width: frame.width, height: frame.height).position(x: frame.midX, y: frame.midY)
                        .preference(key: ChartPlotInsetKey.self, value: frame.minX)
                        .preference(key: AnalyticsPlotWidthKey.self, value: frame.width)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 4) {
                let end = scrollStart.addingTimeInterval(data.visibleDuration - 1)
                Text(scrollStart.formatted(.dateTime.day().month(.abbreviated).year().locale(L10n.locale)) + " – " + end.formatted(.dateTime.day().month(.abbreviated).year().locale(L10n.locale)))
                    .font(.system(size: 9)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
            }
    }

    private var selectedDatesChart: some View {
        chart.chartXAxis {
            AxisMarks(values: detail.axisDates(selectedTrend).map { detail.axisLabel($0) }) { value in
                AxisGridLine(); AxisTick()
                AxisValueLabel { if let label = value.as(String.self) { Text(label).font(.system(size: 10)).fixedSize() } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let frame = proxy.plotFrame.map { geometry[$0] } ?? .zero
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            let label = proxy.value(atX: point.x - frame.minX, as: String.self)
                            selectedDate = items.first { detail.axisLabel($0.date) == label }?.date
                        case .ended: selectedDate = nil
                        }
                    }
                    .preference(key: ChartPlotInsetKey.self, value: frame.minX)
                    .preference(key: AnalyticsPlotWidthKey.self, value: frame.width)
            }
        }
    }

    @ViewBuilder private var tooltip: some View {
        if let selection {
            VStack(alignment: .leading, spacing: 6) {
                Text(periodLabel(selection.date)).font(.system(size: 12, weight: .medium))
                tooltipRow(L("Доходы"), amount: selection.income, color: .moraGreen)
                tooltipRow(L("Расходы"), amount: selection.expense, color: .secondary)
                let slices = data.categoryStacks[selection.date] ?? []
                ForEach(Array(slices.prefix(5))) { slice in
                    tooltipRow(L(slice.name), amount: slice.amount, color: .token(slice.color))
                }
                if slices.count > 5 {
                    tooltipRow(L("Другое"), amount: slices.dropFirst(5).reduce(Decimal(0)) { $0 + $1.amount }, color: .secondary)
                }
            }
            .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3).padding(8)
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func tooltipRow(_ title: String, amount: Decimal, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 12)
            FinancialText(DisplayMoney.string(amount, currency: currency)).font(.caption.weight(.medium))
        }.fixedSize()
    }

    private func periodLabel(_ date: Date) -> String {
        if detail == .months { return date.formatted(.dateTime.month(.wide).year().locale(L10n.locale)) }
        return date.formatted(.dateTime.day().month(.wide).year().locale(L10n.locale))
    }
}

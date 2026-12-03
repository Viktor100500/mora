import AppKit
import SwiftUI
import XCTest
import FinanceCore
@testable import Mora

final class AnalyticsChartTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "America/New_York")!
        return value
    }
    private func date(_ month: Int, _ day: Int = 1) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
    }
    private func ledger() -> Ledger {
        var ledger = Ledger.empty
        ledger.preferences.baseCurrency = "USD"; ledger.preferences.rates = ["USD": 1, "EUR": 2]
        let account = Account(name: "Archived EUR", currency: "EUR", archived: true)
        let groceries = Category(name: "Groceries", icon: "basket", color: "green")
        let housing = Category(name: "Housing", icon: "house", color: "blue")
        ledger.accounts = [account]; ledger.categories = [groceries, housing]
        ledger.transactions = [
            Transaction(date: date(10, 10), merchant: "Prior month", amount: -500, accountID: account.id, categoryID: housing.id),
            Transaction(date: date(11, 1), merchant: "Groceries", amount: -10, accountID: account.id, categoryID: groceries.id),
            Transaction(date: date(11, 1), merchant: "Rent", amount: -30, accountID: account.id, categoryID: housing.id),
            Transaction(date: date(11, 2), merchant: "Uncategorized", amount: -5, accountID: account.id),
            Transaction(date: date(11, 8), merchant: "Income", amount: 100, accountID: account.id, kind: .income),
            Transaction(date: date(11, 30), merchant: "Last day", amount: -15, accountID: account.id, categoryID: groceries.id),
            Transaction(date: date(11, 1), merchant: "Transfer", amount: -999, accountID: account.id, kind: .transfer),
            Transaction(date: date(12, 1), merchant: "Next month", amount: -200, accountID: account.id, categoryID: groceries.id)
        ]
        return ledger
    }

    func testEveryStackEqualsItsExpenseAndRetainsCategoryColorsAndConvertedAmounts() {
        let ledger = ledger()
        for detail: TrendDetail in [.months, .weeks, .days, .selectedDates] {
            let timeline = CashFlowTimeline(ledger: ledger, month: date(11), detail: detail,
                historyMonths: 12, includeCategories: true, calendar: calendar)
            for bucket in timeline.buckets {
                let segments = timeline.expenseSegments(for: bucket.date)
                XCTAssertEqual(segments.last?.upper ?? 0, bucket.expense)
                XCTAssertEqual(segments.first?.lower ?? 0, 0)
                for pair in zip(segments, segments.dropFirst()) { XCTAssertEqual(pair.0.upper, pair.1.lower) }
                for segment in segments {
                    XCTAssertEqual(segment.upper - segment.lower, segment.slice.amount)
                    XCTAssertEqual(segment.slice.color, ledger.category(segment.id)?.color ?? "gray")
                }
            }
            let november = timeline.buckets.filter { $0.date >= date(11) && $0.date < date(12) }
            XCTAssertEqual(november.reduce(Decimal(0)) { $0 + $1.expense }, 120)
            XCTAssertEqual(november.reduce(Decimal(0)) { $0 + $1.income }, 200)
        }
        let timeline = CashFlowTimeline(ledger: ledger, month: date(11), detail: .months, includeCategories: true, calendar: calendar)
        let slices = timeline.categoryStacks[date(11)]!
        XCTAssertEqual(slices.map(\.name), ["Groceries", "Housing", "Без категории"])
        XCTAssertEqual(slices.map(\.amount), [50, 60, 10])
    }

    func testStandardWindowsAndPanningMatchOverviewWithoutChangingMonthlyCategoryReport() {
        let ledger = ledger()
        let standard = CashFlowTimeline(ledger: ledger, month: date(11), detail: .months, historyMonths: 12, includeCategories: true, calendar: calendar)
        XCTAssertEqual(standard.initialStart, date(2025, 12, 1))
        XCTAssertEqual(standard.initialStart.addingTimeInterval(standard.visibleDuration), date(12))
        XCTAssertEqual(standard.visibleBuckets(from: standard.initialStart).count, 12)
        let overview = CashFlowTimeline(ledger: ledger, month: date(11), detail: .months, calendar: calendar)
        XCTAssertEqual(overview.initialStart, date(6), "Overview retains its six-month window")
        XCTAssertTrue(overview.categoryStacks.isEmpty, "Overview does not compute unused category breakdowns")
        for detail: TrendDetail in [.months, .weeks, .days] {
            let data = CashFlowTimeline(ledger: ledger, month: date(11), detail: detail, historyMonths: 12, includeCategories: true, calendar: calendar)
            let moved = data.scrolledStart(from: data.initialStart, horizontalDelta: -600, width: 600)
            XCTAssertEqual(moved.timeIntervalSince(data.initialStart), data.visibleDuration, accuracy: 0.001)
            XCTAssertEqual(data.scrolledStart(from: moved, horizontalDelta: 600, width: 600), data.initialStart)
            XCTAssertEqual(ledger.analyticsReport(ending: date(11), detail: detail).summary.expense, 120)
        }
    }

    private func date(_ year: Int, _ month: Int, _ day: Int = 1) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testBarCentersStayInsideCalendarPeriodsIncludingDSTAndSplitWeeks() {
        for detail: TrendDetail in [.months, .weeks, .days] {
            let data = CashFlowTimeline(ledger: ledger(), month: date(11), detail: detail, historyMonths: 12, includeCategories: true, calendar: calendar)
            let rows = data.buckets.filter { $0.date >= date(11) && $0.date < date(12) }
            for (index, row) in rows.enumerated() {
                let end = index + 1 < rows.count ? rows[index + 1].date : date(12)
                let center = data.barCenter(for: row.date, calendar: calendar)
                XCTAssertGreaterThan(center, row.date); XCTAssertLessThan(center, end)
                XCTAssertEqual(center.timeIntervalSince(row.date), end.timeIntervalSince(row.date) / 2, accuracy: 0.001)
            }
            XCTAssertEqual(Set(rows.map { data.barCenter(for: $0.date, calendar: calendar) }).count, rows.count)
        }
    }

    @MainActor private final class ChartState: ObservableObject {
        @Published var detail: TrendDetail = .months
        @Published var reset = 0
    }
    @MainActor private struct Harness: View {
        let ledger: Ledger
        let month: Date
        @ObservedObject var state: ChartState
        var body: some View {
            VStack {
                TrendDetailPicker(selection: $state.detail, onReselect: { state.reset += 1 })
                IncomeExpenseChart(timeline: CashFlowTimeline(ledger: ledger, month: month, detail: state.detail, historyMonths: 12, includeCategories: true),
                    selectedTrend: ledger.trend(ending: month, detail: state.detail), currency: "USD", resetID: state.reset)
                    .frame(width: 700, height: 280)
            }.padding(20).background(.white).preferredColorScheme(.light)
        }
    }

    @MainActor func testTrackingSurfaceReceivesPanningAndRepeatedSegmentClicksRecreateDefaultViewport() async throws {
        _ = NSApplication.shared
        let state = ChartState(), host = NSHostingView(rootView: Harness(ledger: ledger(), month: date(11), state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            (view as? T) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        try await expectEventually("The Analytics plot must expose the same panning surface as Overview") {
            host.layoutSubtreeIfNeeded()
            return (find(CashFlowInteractionLayer.InputView.self, in: host)?.bounds.width ?? 0) > 500
        }
        for (index, detail) in [TrendDetail.months, .weeks, .days].enumerated() {
            let picker = try XCTUnwrap(find(NSSegmentedControl.self, in: host))
            picker.selectedSegment = index
            picker.sendAction(picker.action, to: picker.target)
            try await expectEventually("Aggregation must follow the native picker") { state.detail == detail }
            try await Task.sleep(for: .milliseconds(80)); host.layoutSubtreeIfNeeded()
            let input = try XCTUnwrap(find(CashFlowInteractionLayer.InputView.self, in: host))
            input.onScroll(-input.bounds.width)
            try await Task.sleep(for: .milliseconds(50)); host.layoutSubtreeIfNeeded()
            let before = try XCTUnwrap(find(CashFlowInteractionLayer.InputView.self, in: host))
            let reset = state.reset
            picker.selectedSegment = index
            picker.sendAction(picker.action, to: picker.target)
            XCTAssertEqual(state.reset, reset + 1, "Clicking the selected segment must still send a reset")
            try await expectEventually("Reselection must discard the panned viewport") {
                host.layoutSubtreeIfNeeded()
                return find(CashFlowInteractionLayer.InputView.self, in: host) !== before
            }
            if let prefix = ProcessInfo.processInfo.environment["MORA_ANALYTICS_SNAPSHOT"] {
                try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: prefix + "-" + detail.rawValue + ".png"))
            }
        }
    }
}

import SwiftUI
import FinanceCore

struct AccountHistoryView: View {
    @EnvironmentObject private var store: FinanceStore
    let account: Account
    @Binding var sheet: EditorSheet?
    let back: () -> Void
    @State private var history: AccountHistory?

    var body: some View {
        VStack(alignment: .leading, spacing: CardLayout.spacing) {
            Button(action: back) { Label(L("Счета"), systemImage: "chevron.left") }
                .buttonStyle(.plain).foregroundStyle(Color.moraGreen)
                .keyboardShortcut("[", modifiers: .command)
            HStack(spacing: 14) {
                IconTile(icon: account.kind.icon, color: account.color, size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(account.name).font(.title.bold()).lineLimit(1)
                    Text(L(account.kind.title) + (account.archived ? L(" · архив") : ""))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                FinancialText(DisplayMoney.string(store.reportBalance(account), currency: account.currency))
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                GlassEditButton(title: "Редактировать счет") { sheet = .account(account) }
            }
            if let history {
                if history.count == 0 {
                    ContentUnavailableView(L("Операций нет"), systemImage: "arrow.left.arrow.right")
                } else {
                    HStack(alignment: .top, spacing: CardLayout.spacing) {
                        Card(padding: 0, fillsHeight: true) {
                            transactions(history)
                        }
                        Card(padding: 0, fillsHeight: true) {
                            categories(history)
                        }.frame(minWidth: 230, idealWidth: 275, maxWidth: 310)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: store.revision) {
            let id = account.id, snapshot = store.ledger.withoutChangeHistory()
            var result = await BackgroundWork.shared.perform { AccountHistory(accountID: id, ledger: snapshot) }
            guard !Task.isCancelled else { return }
            result.preservePosition(from: history)
            history = result
        }
    }

    private func transactions(_ data: AccountHistory) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Операции")).font(.headline)
                Text(data.count.formatted()).foregroundStyle(.secondary)
                Spacer()
                if let group = data.groups.first(where: { $0.id == data.selection }) {
                    Button { history?.select(nil) } label: {
                        HStack {
                            Text(group.category?.name ?? L(group.fallbackTitle)).lineLimit(1)
                            Image(systemName: "xmark.circle.fill")
                        }
                    }.buttonStyle(.plain).foregroundStyle(Color.moraGreen).help(L("Все операции"))
                }
            }.padding(18)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(data.visibleRows) { row in
                        Button { sheet = .transaction(row) } label: {
                            TransactionRow(transaction: row, ledger: store.ledger, showsNote: true, historyAccount: account)
                                .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .bottom) { Divider().padding(.leading, 64) }
                    }
                    if data.visibleRows.count < data.count, let last = data.visibleRows.last {
                        ProgressView().controlSize(.small).padding().id("more-\(last.id)")
                            .onAppear { history?.loadMore(after: last.id) }
                    }
                }
            }.id(data.selection)
        }
    }

    private func categories(_ data: AccountHistory) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Категории")).font(.headline)
                Spacer()
                Text(L("За всё время")).foregroundStyle(.secondary).font(.caption)
            }.padding(18)
            Divider()
            ScrollView {
                VStack(spacing: 4) {
                    filterButton(nil, selected: data.selection == nil)
                    ForEach(data.groups) { group in
                        filterButton(group, selected: data.selection == group.id)
                    }
                }.padding(8)
            }
        }
    }

    private func filterButton(_ group: AccountHistory.Group?, selected: Bool) -> some View {
        Button {
            if group != nil || !selected { history?.select(selected ? nil : group?.id) }
        } label: {
            HStack(spacing: 10) {
                IconTile(icon: group?.icon ?? "list.bullet", color: group?.category?.color ?? "gray", size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text((group?.category?.name ?? L(group?.fallbackTitle ?? "Все операции")) + (group.map { " · \($0.count)" } ?? ""))
                        .font(.body.weight(.medium)).lineLimit(2)
                    if let group {
                        FinancialText((group.total > 0 ? "+" : "") + DisplayMoney.string(group.total, currency: account.currency))
                            .font(.callout).foregroundStyle(group.total > 0 ? Color.moraGreen : .secondary)
                    }
                }
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").foregroundStyle(Color.moraGreen) }
            }
            .padding(10).background(selected ? Color.moraGreen.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

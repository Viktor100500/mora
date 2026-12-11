import SwiftUI
import FinanceCore

struct WalletDuplicateReview: View {
    @EnvironmentObject private var cloud: CloudSync
    @EnvironmentObject private var store: FinanceStore
    @Environment(\.dismiss) private var dismiss
    let conflict: CloudCaptureConflict
    @State private var selection: UUID?
    @State private var saving = false
    @State private var failure: String?
    @State private var keepAll = false

    private var current: CloudCaptureConflict {
        cloud.pending.compactMap(\.potential_duplicate).first { $0.id == conflict.id } ?? conflict
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(L("Возможный дубликат"), systemImage: "doc.on.doc")
                        .font(.headline).foregroundStyle(.orange)
                    Text(L("Совпадают сумма, валюта и время покупки. Проверьте счёт и название продавца."))
                    Text(L("Выберите запись: останется один расход. Остальные записи этой покупки не будут учитываться."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section(L("Какую запись оставить?")) {
                    ForEach(current.candidates) { option in
                        Button {
                            selection = option.id; keepAll = false
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: selection == option.id && !keepAll ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selection == option.id && !keepAll ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(store.ledger.account(option.account_id)?.name ?? option.card ?? L("Счёт недоступен"))
                                        .font(.headline)
                                    Text(option.merchant)
                                    Text(option.amount + " " + option.currency).font(.subheadline.monospacedDigit())
                                    if let transaction = option.transaction, let account = store.ledger.account(option.account_id) {
                                        Text(L("Уже учтено:") + " " + Money.plain(abs(transaction.amount)) + " " + account.currency)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text([option.card ?? "", option.date.formatted(date: .abbreviated, time: .standard)]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(store.ledger.account(option.account_id)?.archived != false)
                        .accessibilityAddTraits(selection == option.id && !keepAll ? .isSelected : [])
                    }
                }
                Section {
                    Button { keepAll = true; selection = nil } label: {
                        Label(L("Это разные покупки — оставить все"), systemImage: keepAll ? "checkmark.circle.fill" : "circle")
                    }.buttonStyle(.plain)
                    Button {
                        Task { await save() }
                    } label: {
                        HStack {
                            Spacer()
                            if saving { ProgressView().controlSize(.small) }
                            Text(L("Подтвердить"))
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || (selection == nil && !keepAll))
                    if let failure { Text(failure).foregroundStyle(.red).font(.caption) }
                }
            }
            .disabled(saving)
            .navigationTitle(L("Проверка покупки"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("Закрыть")) { dismiss() }.disabled(saving) }
            }
            .onChange(of: current.revision) { _, _ in selection = nil; keepAll = false }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 480, idealHeight: 650)
        #endif
    }

    private func save() async {
        let reviewed = current
        saving = true; failure = nil
        let success = await cloud.resolveDuplicate(reviewed, keeping: keepAll ? nil : selection)
        saving = false
        if success { dismiss() }
        else { failure = L("Не удалось сохранить выбор. Проверьте подключение и повторите.") }
    }
}

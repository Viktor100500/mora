import Foundation
import WebKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public struct CardConversion: Codable, Equatable, Sendable {
    public var originalAmount: Decimal
    public var originalCurrency: String
    public var accountCurrency: String
    public var rate: Decimal
    public var date: Date
    public var provider: String = "Visa"
    /// The bank's own charged amount from a statement; its rate already includes every fee.
    public static let statementProvider = "Statement"
    public var isStatement: Bool { provider == Self.statementProvider }
    /// Snapshot of the account fee at booking time, independent of later settings.
    public var bankFeePercent: Decimal? = nil
    public var feePercent: Decimal { bankFeePercent ?? 0 }
    /// Present only when a failed refresh used the last successful quote for this pair.
    public var cachedRateDate: Date? = nil
    public var rateDate: Date { cachedRateDate ?? date }
    public var cachedRateNote: String? {
        cachedRateDate.map { "Visa: использован сохранённый курс от \(Dates.string($0))." }
    }
    public func annotating(_ note: String) -> String {
        if isStatement {
            let source = "Сумма по выписке банка: 1 \(originalCurrency) = \(Money.plain(rate)) \(accountCurrency)."
            return note.contains(source) ? note : [note, source].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if provider == "Manual" {
            let source = "Курс вручную: 1 \(originalCurrency) = \(Money.plain(rate)) \(accountCurrency)."
            return note.contains(source) ? note : [note, source].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        guard let cachedRateNote, !note.contains(cachedRateNote) else { return note }
        return [note, cachedRateNote].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public init(originalAmount: Decimal, originalCurrency: String, accountCurrency: String, rate: Decimal, date: Date,
                provider: String = "Visa", bankFeePercent: Decimal? = nil) {
        self.originalAmount = originalAmount; self.originalCurrency = originalCurrency; self.accountCurrency = accountCurrency
        self.rate = rate; self.date = date; self.provider = provider; self.bankFeePercent = bankFeePercent
    }

    /// Recover a genuine saved Visa quote on a device whose own cache is empty.
    /// Manual quotes never become automatic Visa estimates.
    public static func savedVisaConversion(amount: Decimal, from: String, to: String, date: Date,
                                           transactions: [Transaction]) -> CardConversion? {
        let saved = transactions.compactMap(\.conversion).filter {
            $0.provider == "Visa" && $0.originalCurrency == from && $0.accountCurrency == to
                && $0.rate > 0 && !$0.rate.isNaN && $0.rateDate <= date
        }.max { $0.rateDate < $1.rateDate }
        guard let saved else { return nil }
        var value = CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to,
                                   rate: saved.rate, date: Calendar.current.startOfDay(for: date))
        value.cachedRateDate = saved.rateDate
        return value
    }

    public func applyingFee(of account: Account) -> CardConversion {
        var value = self
        if isStatement { return value }
        value.bankFeePercent = originalAmount < 0 && account.bankFeePercent != 0 ? account.bankFeePercent : nil
        return value
    }

    public func convertedAmount() throws -> Decimal {
        guard originalAmount != 0, !originalAmount.isNaN, rate > 0, !rate.isNaN,
              !feePercent.isNaN, feePercent >= 0, feePercent <= 100,
              originalAmount < 0 || feePercent == 0,
              Locale.isoCurrencyCodeSet.contains(originalCurrency),
              Locale.isoCurrencyCodeSet.contains(accountCurrency), originalCurrency != accountCurrency else {
            throw LedgerError.invalid("Некорректный пересчет валюты операции.")
        }
        let rounded = CurrencyPrecision.rounded(originalAmount * rate * (1 + feePercent / 100), currency: accountCurrency)
        guard rounded != 0, !rounded.isNaN else { throw LedgerError.invalid("Сумма после пересчета меньше минимальной единицы валюты счета.") }
        return rounded
    }
}

/// Uses the public Visa calculator. Only a unit amount, currencies and date leave the device.
@MainActor
public final class VisaRateClient {
    public static let shared = VisaRateClient()
    public static let calculatorURL = URL(string: "https://www.visa.co.uk/support/consumer/travel-support/exchange-rate-calculator.html")!
    /// One deadline for loading the page, selecting currencies and calculating the quote.
    public static let requestTimeout: TimeInterval = 25
    private let cache: VisaRateCache
    private let fetchRate: @MainActor @Sendable (String, String, Date) async throws -> Decimal
    private let now: @Sendable () -> Date
    private let timeout: TimeInterval
    private var inFlight: [String: Task<VisaRateResult, Error>] = [:]
    private var failedAt: [String: Date] = [:]

    public convenience init() {
        let files = FileManager.default
        let directory = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.mora.finance.local", isDirectory: true)
        let legacy = files.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("com.mora.finance.local/visa-rates.json")
        self.init(cacheURL: directory.appendingPathComponent("visa-rates.json"), legacyCacheURL: legacy,
                  fetchRate: { try await VisaCalculator().fetch(from: $0, to: $1, date: $2) })
    }

    init(cacheURL: URL?, legacyCacheURL: URL? = nil, now: @escaping @Sendable () -> Date = { Date() },
         timeout: TimeInterval = VisaRateClient.requestTimeout,
         fetchRate: @escaping @MainActor @Sendable (String, String, Date) async throws -> Decimal) {
        cache = VisaRateCache(fileURL: cacheURL, legacyURL: legacyCacheURL)
        self.now = now; self.timeout = timeout; self.fetchRate = fetchRate
    }

    public func conversion(amount: Decimal, from: String, to: String, date: Date,
                           history: [Transaction] = []) async throws -> CardConversion {
        let result: VisaRateResult
        do { result = try await quote(from: from, to: to, date: date) }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            guard let saved = CardConversion.savedVisaConversion(amount: amount, from: from, to: to, date: date,
                                                                 transactions: history) else { throw error }
            _ = try saved.convertedAmount()
            return saved
        }
        var value = CardConversion(originalAmount: amount, originalCurrency: from, accountCurrency: to,
                                   rate: result.quote.rate, date: Calendar.current.startOfDay(for: date))
        value.cachedRateDate = result.isFallback ? result.quote.date : nil
        _ = try value.convertedAmount()
        return value
    }

    public func rate(from: String, to: String, date: Date) async throws -> Decimal {
        try await quote(from: from, to: to, date: date).quote.rate
    }

    private func quote(from: String, to: String, date: Date) async throws -> VisaRateResult {
        try Task.checkCancellation()
        guard Locale.isoCurrencyCodeSet.contains(from), Locale.isoCurrencyCodeSet.contains(to), from != to else {
            throw LedgerError.invalid("Выберите поддерживаемую валюту покупки и счет.")
        }
        let timestamp = now()
        let day = Int(floor(timestamp.timeIntervalSince1970 / 86_400))
        let pair = "\(from)|\(to)"
        let key = "\(day)|\(Dates.string(date))|\(pair)"
        let result: VisaRateResult
        if let cached = await cache.quote(for: key) {
            result = VisaRateResult(quote: cached, isFallback: false)
        } else if let failed = failedAt[pair], timestamp.timeIntervalSince(failed) >= 0,
                  timestamp.timeIntervalSince(failed) < 60, let last = await cache.latest(for: pair) {
            result = VisaRateResult(quote: last, isFallback: true)
        } else if let task = inFlight[key] {
            result = try await task.value
        } else {
            // Shared work survives a cancelled editor preview so a queued save can reuse it.
            let task = Task { [self] in
                do {
                    let rate = try await VisaRateRequest().run(timeout: timeout) { [fetchRate] in
                        try await fetchRate(from, to, date)
                    }
                    guard rate > 0, !rate.isNaN else { throw LedgerError.invalid("Visa вернула некорректный курс. Операция не сохранена.") }
                    let quote = VisaQuote(rate: rate, date: Calendar.current.startOfDay(for: date), fetchedAt: now())
                    await cache.store(quote, for: key, pair: pair, day: day)
                    failedAt[pair] = nil
                    return VisaRateResult(quote: quote, isFallback: false)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failedAt[pair] = now()
                    guard let last = await cache.latest(for: pair) else { throw error }
                    return VisaRateResult(quote: last, isFallback: true)
                }
            }
            inFlight[key] = task
            defer { inFlight[key] = nil }
            result = try await task.value
        }
        try Task.checkCancellation()
        return result
    }
}

private struct VisaQuote: Codable, Sendable {
    let rate: Decimal
    let date: Date
    let fetchedAt: Date
    var isValid: Bool {
        rate > 0 && !rate.isNaN && date.timeIntervalSince1970.isFinite && fetchedAt.timeIntervalSince1970.isFinite
    }
}
private struct VisaRateResult: Sendable {
    let quote: VisaQuote
    let isFallback: Bool
}

/// An unstructured race bounds even a non-cooperative web callback. Late results cannot
/// overwrite a timeout or warm the cache; cancellation stops the calculator's polling.
@MainActor
private final class VisaRateRequest {
    private var continuation: CheckedContinuation<Decimal, Error>?
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    func run(timeout: TimeInterval, fetch: @escaping @MainActor @Sendable () async throws -> Decimal) async throws -> Decimal {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            worker = Task {
                do { finish(.success(try await fetch())) }
                catch { finish(.failure(error)) }
            }
            timer = Task {
                do { try await Task.sleep(for: .seconds(timeout)); finish(.failure(URLError(.timedOut))) }
                catch { }
            }
        }
    }
    private func finish(_ result: Result<Decimal, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        worker?.cancel(); timer?.cancel()
        worker = nil; timer = nil
        continuation.resume(with: result)
    }
}

/// Application Support keeps last-known pairs across restarts and system cache cleanup.
/// Optional persistence never turns a successful quote into a failed purchase.
private actor VisaRateCache {
    private struct Contents: Codable {
        var daily: [String: VisaQuote] = [:]
        var latest: [String: VisaQuote] = [:]
    }
    private let fileURL: URL?
    private let legacyURL: URL?
    private var contents: Contents?
    init(fileURL: URL?, legacyURL: URL?) { self.fileURL = fileURL; self.legacyURL = legacyURL }
    private func load() {
        guard contents == nil else { return }
        contents = Contents()
        for url in [fileURL, legacyURL].compactMap({ $0 }) {
            guard let data = try? Data(contentsOf: url) else { continue }
            if let decoded = try? JSONDecoder().decode(Contents.self, from: data) {
                contents = Contents(daily: decoded.daily.filter { $0.value.isValid }, latest: decoded.latest.filter { $0.value.isValid })
                return
            }
            // Migrate the old day|purchase-date|from|to decimal dictionary, preserving all pairs.
            guard let legacy = try? JSONDecoder().decode([String: Decimal].self, from: data) else { continue }
            for (key, rate) in legacy {
                let parts = key.split(separator: "|").map(String.init)
                guard parts.count == 4, let day = Int(parts[0]), let date = Dates.parse(parts[1]),
                      Locale.isoCurrencyCodeSet.contains(parts[2]), Locale.isoCurrencyCodeSet.contains(parts[3]),
                      parts[2] != parts[3] else { continue }
                let quote = VisaQuote(rate: rate, date: date, fetchedAt: Date(timeIntervalSince1970: Double(day) * 86_400))
                guard quote.isValid else { continue }
                contents?.daily[key] = quote
                let pair = "\(parts[2])|\(parts[3])"
                if contents?.latest[pair].map({ $0.fetchedAt > quote.fetchedAt || ($0.fetchedAt == quote.fetchedAt && $0.date > quote.date) }) != true {
                    contents?.latest[pair] = quote
                }
            }
            persist()
            return
        }
    }
    func quote(for key: String) -> VisaQuote? { load(); return contents?.daily[key] }
    func latest(for pair: String) -> VisaQuote? { load(); return contents?.latest[pair] }
    func store(_ quote: VisaQuote, for key: String, pair: String, day: Int) {
        load()
        let daily = contents?.daily.filter { $0.key.hasPrefix("\(day)|") } ?? [:]
        contents?.daily = daily
        contents?.daily[key] = quote
        contents?.latest[pair] = quote
        persist()
    }
    private func persist() {
        guard let fileURL, let contents, let data = try? JSONEncoder().encode(contents) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}

@MainActor
final class VisaCalculator: NSObject, WKNavigationDelegate {
    static func decodeRate(_ data: Data, from: String, to: String, date: String) throws -> Decimal {
        struct Response: Decodable {
            struct Original: Decodable { let fromCurrency: String; let toCurrency: String }
            let originalValues: Original
            let conversionInputDate: String
            let status: String
            let rate: Decimal
            private enum CodingKeys: String, CodingKey { case originalValues, conversionInputDate, status, fxRateWithAdditionalFee }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                originalValues = try c.decode(Original.self, forKey: .originalValues)
                conversionInputDate = try c.decode(String.self, forKey: .conversionInputDate)
                status = try c.decode(String.self, forKey: .status)
                if let text = try? c.decode(String.self, forKey: .fxRateWithAdditionalFee),
                   text.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
                   let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) { rate = value }
                else { rate = try c.decode(Decimal.self, forKey: .fxRateWithAdditionalFee) }
            }
        }
        guard data.count <= 64000, let response = try? JSONDecoder().decode(Response.self, from: data),
              response.status == "success", response.originalValues.fromCurrency == from,
              response.originalValues.toCurrency == to, response.conversionInputDate == date,
              response.rate > 0, !response.rate.isNaN else {
            throw LedgerError.invalid("Visa вернула некорректный курс. Операция не сохранена.")
        }
        return response.rate
    }
    private var webView: WKWebView!
    private var navigationError: Error?

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { navigationError = error }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { navigationError = error }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { navigationError = URLError(.networkConnectionLost) }

    private enum ScriptValue: Sendable, Equatable { case text(String), flag(Bool) }
    private func evaluate(_ script: String) async throws -> ScriptValue? {
        return try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error { continuation.resume(throwing: error) }
                else if let text = value as? String { continuation.resume(returning: .text(text)) }
                else if let flag = value as? Bool { continuation.resume(returning: .flag(flag)) }
                else { continuation.resume(returning: nil) }
            }
        }
    }
    private func waitFor(_ script: String) async throws -> ScriptValue {
        for _ in 0..<80 {
            try Task.checkCancellation()
            if let navigationError { throw navigationError }
            if let result = try? await evaluate(script), result != .flag(false) { return result }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw LedgerError.invalid("Visa не вернула курс. Проверьте интернет-соединение и повторите получение курса. Операция не сохранена.")
    }
    func fetch(from: String, to: String, date: Date) async throws -> Decimal {
        #if canImport(AppKit)
        _ = NSApplication.shared
        #endif
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800), configuration: configuration)
        webView.navigationDelegate = self
        #if canImport(UIKit) && !canImport(AppKit)
        // iOS throttles scripts in a web view outside a window. Keep the
        // calculator in the key window, invisible and without touches.
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.01
        webView.isAccessibilityElement = false
        webView.accessibilityElementsHidden = true
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        window?.insertSubview(webView, at: 0)
        defer { webView.removeFromSuperview() }
        #endif
        defer { webView.stopLoading(); webView.navigationDelegate = nil }
        webView.load(URLRequest(url: VisaRateClient.calculatorURL, timeoutInterval: 20))
        _ = try await waitFor("location.hostname === 'www.visa.co.uk' && document.readyState === 'complete'")
        let parts = Dates.string(date).split(separator: "-")
        let exchangeDate = "\(parts[1])/\(parts[2])/\(parts[0])"
        // This is the same public endpoint and direction used by Visa's calculator.
        // Keep the request in its first-party WebKit context; raw HTTP clients can
        // receive 403 while the calculator works. No merchant or purchase amount is sent.
        let text: String = try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript("""
                const params = new URLSearchParams({amount:'1', fee:'0', utcConvertedDate:date,
                    exchangedate:date, fromCurr:to, toCurr:from});
                const response = await fetch('/cmsapi/fx/rates?' + params, {credentials:'same-origin'});
                if (!response.ok) throw Error('Visa HTTP ' + response.status);
                const body = await response.text();
                if (body.length > 64000) throw Error('Invalid Visa response');
                return body;
                """, arguments: ["from": from, "to": to, "date": exchangeDate], in: nil, in: .page) { result in
                    switch result {
                    case .success(let value):
                        if let text = value as? String { continuation.resume(returning: text) }
                        else { continuation.resume(throwing: CloudAPIError.invalidResponse) }
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }
        }
        let rate = try Self.decodeRate(Data(text.utf8), from: from, to: to, date: exchangeDate)
        return rate
    }
}

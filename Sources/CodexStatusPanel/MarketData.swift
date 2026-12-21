// 行情数据模型、批量报价、交易时段判断和固定快照缓存。

import Foundation
import CoreFoundation

enum StockQuoteSource: String, Codable {
    case eastMoney
    case tencent
}

struct StockQuote: Codable, Equatable {
    let secid: String
    let code: String
    let name: String
    let latest: Double
    let change: Double
    let changePercent: Double
    let volume: Double?
    let amount: Double?
    let fetchedAt: Date
    var source: StockQuoteSource?

    var activitySignature: String {
        let components: [String] = [
            secid,
            String(latest),
            String(change),
            String(changePercent),
            volume.map { String($0) } ?? "-",
            amount.map { String($0) } ?? "-",
        ]
        return components.joined(separator: "|")
    }

    func hasSameMarketValues(as other: StockQuote) -> Bool {
        activitySignature == other.activitySignature
    }
}

struct StockQuotePresentation: Equatable {
    let configuration: StockQuoteConfiguration
    var quote: StockQuote?
    var isCached: Bool
    var isOffline: Bool

    var displayName: String {
        configuration.name ?? quote?.name ?? configuration.secid
    }

    var badge: String {
        configuration.badge ?? (configuration.secid.hasPrefix("1.") ? "沪" : "深")
    }

    var direction: Int {
        guard let percent = quote?.changePercent else { return 0 }
        return percent > 0 ? 1 : (percent < 0 ? -1 : 0)
    }
}

enum StockMarketDisplayState: String, Equatable {
    case unconfigured
    case loading
    case cached
    case verifying
    case trading
    case preOpen
    case lunchClosed
    case closed
    case weekend
    case holiday
    case stale
    case retrying
    case offline

    var text: String {
        switch self {
        case .unconfigured: return "未配置"
        case .loading: return "读取中"
        case .cached: return "上次数据"
        case .verifying: return "核验中"
        case .trading: return "交易中"
        case .preOpen: return "未开盘"
        case .lunchClosed: return "午间休市"
        case .closed: return "已收盘"
        case .weekend, .holiday: return "休市"
        case .stale: return "未更新"
        case .retrying: return "重试中"
        case .offline: return "离线"
        }
    }

    var symbolName: String {
        switch self {
        case .unconfigured: return "slider.horizontal.3"
        case .loading, .retrying: return "arrow.clockwise"
        case .cached: return "clock.fill"
        case .verifying: return "ellipsis.circle"
        case .trading: return "play.circle.fill"
        case .preOpen: return "clock.fill"
        case .lunchClosed, .closed, .weekend, .holiday:
            return "pause.circle.fill"
        case .stale: return "exclamationmark.triangle.fill"
        case .offline: return "wifi.slash"
        }
    }

    var dimsQuotes: Bool {
        self != .trading && self != .verifying && self != .loading
    }
}

enum StockSessionPeriod: Equatable {
    case preOpen
    case morningTrading
    case lunchClosed
    case afternoonTrading
    case closed
    case weekend
    case holiday

    var expectsTrading: Bool {
        self == .morningTrading || self == .afternoonTrading
    }

    func showsBoard(enabled: Bool) -> Bool {
        enabled && expectsTrading
    }

    var displayState: StockMarketDisplayState {
        switch self {
        case .preOpen: return .preOpen
        case .morningTrading, .afternoonTrading: return .verifying
        case .lunchClosed: return .lunchClosed
        case .closed: return .closed
        case .weekend: return .weekend
        case .holiday: return .holiday
        }
    }
}

struct StockActivityTracker {
    private(set) var consecutiveFailures = 0

    mutating func recordRefresh(succeeded: Bool) {
        // 断线期间没有观测值，不能计入行情连续不变的时长。
        if succeeded && consecutiveFailures > 0 {
            reset(signature: lastSignature)
        }
        consecutiveFailures = succeeded ? 0 : min(consecutiveFailures + 1, 4)
    }

    private(set) var lastSignature: String?
    private(set) var unchangedCount = 0
    private(set) var unchangedSince: Date?
    private(set) var hasObservedActivity = false

    mutating func reset(signature: String?) {
        consecutiveFailures = 0
        lastSignature = signature
        unchangedCount = 0
        unchangedSince = nil
        hasObservedActivity = false
    }

    mutating func observe(
        signature: String,
        at date: Date
    ) -> StockMarketDisplayState {
        if let previous = lastSignature, previous == signature {
            unchangedCount += 1
            if unchangedSince == nil {
                unchangedSince = date
            }
            let duration = date.timeIntervalSince(unchangedSince ?? date)
            if unchangedCount >= 3 && duration >= 90 {
                return .stale
            }
            return hasObservedActivity ? .trading : .verifying
        }

        hasObservedActivity = lastSignature != nil
        lastSignature = signature
        unchangedCount = 0
        unchangedSince = nil
        return hasObservedActivity ? .trading : .verifying
    }
}

func stockQuoteTime(_ date: Date) -> String {
    let calendar = stockMarketCalendar()
    let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
    if calendar.isDateInToday(date) {
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
    return String(format: "%02d-%02d", parts.month ?? 0, parts.day ?? 0)
}

func stockMarketCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "zh_CN")
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return calendar
}

// 交易所年度休市安排，按上海日期记录。调休周末仍然休市。
// 2026 上交所年度休市表，2027 参考中金所 2026-12-18 休市通知。
private let stockHolidays: [Int: [ClosedRange<Int>]] = [
    2026: [101...103, 215...223, 404...406, 501...505, 619...621, 925...927, 1001...1007],
    2027: [101...103, 205...213, 403...405, 501...505, 609...609, 915...915, 1001...1007],
]

func stockSessionPeriod(
    at date: Date,
    calendar: Calendar = stockMarketCalendar()
) -> StockSessionPeriod {
    let weekday = calendar.component(.weekday, from: date)
    if weekday == 1 || weekday == 7 { return .weekend }
    let day = calendar.component(.month, from: date) * 100 + calendar.component(.day, from: date)
    if stockHolidays[calendar.component(.year, from: date)]?.contains(where: { $0.contains(day) }) == true {
        return .holiday
    }

    let minute = calendar.component(.hour, from: date) * 60
        + calendar.component(.minute, from: date)
    switch minute {
    case ..<570: return .preOpen
    case 570..<690: return .morningTrading
    case 690..<780: return .lunchClosed
    case 780..<900: return .afternoonTrading
    default: return .closed
    }
}

func nextStockSessionBoundary(
    after date: Date,
    calendar: Calendar = stockMarketCalendar()
) -> Date? {
    let boundaryMinutes = [570, 690, 780, 900]
    for dayOffset in 0...14 {
        guard let day = calendar.date(byAdding: .day, value: dayOffset, to: date) else {
            continue
        }
        let period = stockSessionPeriod(at: day, calendar: calendar)
        guard period != .weekend && period != .holiday else { continue }
        for minute in boundaryMinutes {
            guard let candidate = calendar.date(
                bySettingHour: minute / 60,
                minute: minute % 60,
                second: 0,
                of: day
            ), candidate > date else { continue }
            return candidate
        }
    }
    return nil
}

enum EastMoneyMarketClientError: LocalizedError, Equatable {
    case invalidSecID(String)
    case invalidURL(String)
    case invalidResponse(String)
    case server(String, Int)
    case api(String, Int)
    case missingData(String)
    case invalidQuote(String)
    case responseTooLarge(String)
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .invalidSecID(let secid):
            return "\(secid) 行情代码无效"
        case .invalidURL(let secid):
            return "\(secid) 行情地址无法构造"
        case .invalidResponse(let secid):
            return "\(secid) 行情响应无效"
        case .server(let secid, let status):
            return "\(secid) 行情接口返回 HTTP \(status)"
        case .api(let secid, let rc):
            return "\(secid) 行情接口返回 rc=\(rc)"
        case .missingData(let secid):
            return "\(secid) 行情接口没有数据"
        case .invalidQuote(let secid):
            return "\(secid) 行情字段格式异常"
        case .responseTooLarge(let secid):
            return "\(secid) 行情响应超过 64 KiB"
        case .timedOut(let secid):
            return "\(secid) 行情请求超时"
        }
    }
}

final class EastMoneyMarketClient {
    static let maximumResponseBytes = 64 * 1024

    private let loader: HTTPDataLoading
    private let fallbackLoader: HTTPDataLoading
    private let totalTimeout: TimeInterval
    private let scheduleTimeout: (TimeInterval, @escaping () -> Void) -> Void

    init(
        loader: HTTPDataLoading = BoundedURLSessionDataLoader(
            maximumResponseBytes: EastMoneyMarketClient.maximumResponseBytes,
            allowedRedirectHosts: [
                "push2.eastmoney.com",
                "push2delay.eastmoney.com",
            ],
            maximumRedirects: 2
        ),
        fallbackLoader: HTTPDataLoading = BoundedURLSessionDataLoader(
            maximumResponseBytes: EastMoneyMarketClient.maximumResponseBytes
        ),
        totalTimeout: TimeInterval = 8,
        scheduleTimeout: @escaping (TimeInterval, @escaping () -> Void) -> Void = {
            delay, action in
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + delay,
                execute: action
            )
        }
    ) {
        self.loader = loader
        self.fallbackLoader = fallbackLoader
        self.totalTimeout = max(0.001, totalTimeout)
        self.scheduleTimeout = scheduleTimeout
    }

    @discardableResult
    func fetch(
        secid: String,
        completion: @escaping (Result<StockQuote, Error>) -> Void
    ) -> HTTPDataTasking? {
        fetchBatch(secids: [secid], source: .eastMoney) { result in
            completion(result.flatMap { quotes in
                guard let quote = quotes[secid] else {
                    return .failure(EastMoneyMarketClientError.invalidQuote(secid))
                }
                return .success(quote)
            })
        }
    }

    func fetchBatch(
        secids: [String], source: StockQuoteSource,
        completion: @escaping (Result<[String: StockQuote], Error>) -> Void
    ) -> HTTPDataTasking? {
        let secid = secids.count == 1 ? secids[0] : source.rawValue
        let request: URLRequest
        do {
            request = try Self.request(secids: secids, source: source)
        } catch {
            completion(.failure(error))
            return nil
        }

        let completionGate = HTTPCompletionGate()
        let transport = source == .eastMoney ? loader : fallbackLoader
        let task = transport.loadData(with: request) { data, response, error in
            guard completionGate.claim() else { return }
            if let error {
                let mapped: Error = error is HTTPDataLoaderError
                    ? EastMoneyMarketClientError.responseTooLarge(secid)
                    : error
                completion(.failure(mapped))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(
                    EastMoneyMarketClientError.invalidResponse(secid)
                ))
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                completion(.failure(
                    EastMoneyMarketClientError.server(secid, http.statusCode)
                ))
                return
            }
            guard let data else {
                completion(.failure(
                    EastMoneyMarketClientError.invalidResponse(secid)
                ))
                return
            }
            completion(Self.decodeBatch(data: data, secids: secids, source: source))
        }
        scheduleTimeout(totalTimeout) {
            guard completionGate.claim() else { return }
            task.cancel()
            completion(.failure(EastMoneyMarketClientError.timedOut(secid)))
        }
        return task
    }

    static func request(secids: [String], source: StockQuoteSource) throws -> URLRequest {
        guard (1...maximumVisibleStockRows).contains(secids.count),
              secids.allSatisfy(isValidStockSecID) else {
            throw EastMoneyMarketClientError.invalidSecID("A股")
        }
        var components = URLComponents()
        components.scheme = "https"
        switch source {
        case .eastMoney:
            components.host = "push2.eastmoney.com"
            components.path = "/api/qt/ulist.np/get"
            components.queryItems = [
                URLQueryItem(name: "secids", value: secids.joined(separator: ",")),
                URLQueryItem(name: "fltt", value: "2"),
                URLQueryItem(name: "invt", value: "2"),
                URLQueryItem(name: "fields", value: "f2,f3,f4,f5,f6,f12,f13,f14"),
            ]
        case .tencent:
            components.host = "qt.gtimg.cn"
            components.path = "/q=" + secids.map(tencentSymbol).joined(separator: ",")
        }
        guard let url = components.url else {
            throw EastMoneyMarketClientError.invalidURL(source.rawValue)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")
        return request
    }

    private static func tencentSymbol(_ secid: String) -> String {
        (secid.hasPrefix("1.") ? "sh" : "sz") + secid.suffix(6)
    }

    static func decodeQuote(
        data: Data, secid: String, fetchedAt: Date = Date()
    ) -> Result<StockQuote, Error> {
        decodeBatch(data: data, secids: [secid], source: .eastMoney, fetchedAt: fetchedAt)
            .flatMap { quotes in
                guard let quote = quotes[secid] else {
                    return .failure(EastMoneyMarketClientError.invalidQuote(secid))
                }
                return .success(quote)
            }
    }

    static func decodeBatch(
        data: Data, secids: [String], source: StockQuoteSource, fetchedAt: Date = Date()
    ) -> Result<[String: StockQuote], Error> {
        let label = secids.count == 1 ? secids[0] : source.rawValue
        guard data.count <= maximumResponseBytes else {
            return .failure(EastMoneyMarketClientError.responseTooLarge(label))
        }
        if source == .tencent {
            let quotes = decodeTencent(data: data, secids: secids, fetchedAt: fetchedAt)
            return quotes.isEmpty ? .failure(EastMoneyMarketClientError.invalidQuote(label)) : .success(quotes)
        }
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rc = response["rc"] as? Int, number(response["rc"]) != nil else {
            return .failure(EastMoneyMarketClientError.invalidResponse(label))
        }
        guard rc == 0 else { return .failure(EastMoneyMarketClientError.api(label, rc)) }
        guard let payload = response["data"] as? [String: Any] else {
            return .failure(EastMoneyMarketClientError.missingData(label))
        }
        // diff 可能是数组，也可能是按序号索引的对象。逐行解析，坏行单独补查。
        let rows = payload["diff"] as? [Any]
            ?? (payload["diff"] as? [String: Any]).map { Array($0.values) } ?? []
        var quotes: [String: StockQuote] = [:]
        for case let row as [String: Any] in rows {
            guard let code = row["f12"] as? String,
                  let market = number(row["f13"]), market == 0 || market == 1,
                  let name = row["f14"] as? String, !name.isEmpty,
                  let latest = number(row["f2"]), latest > 0,
                  let percent = number(row["f3"]), let change = number(row["f4"]) else { continue }
            let id = "\(Int(market)).\(code)"
            guard secids.contains(id), isValidStockSecID(id) else { continue }
            quotes[id] = StockQuote(
                secid: id, code: code, name: String(name.prefix(32)), latest: latest,
                change: change, changePercent: percent, volume: number(row["f5"]),
                amount: number(row["f6"]), fetchedAt: fetchedAt, source: .eastMoney
            )
        }
        return quotes.isEmpty ? .failure(EastMoneyMarketClientError.invalidQuote(label)) : .success(quotes)
    }

    private static func number(_ value: Any?) -> Double? {
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite {
            return n.doubleValue
        }
        guard let text = value as? String, let n = Double(text), n.isFinite else { return nil }
        return n
    }

    private static func decodeTencent(
        data: Data, secids: [String], fetchedAt: Date
    ) -> [String: StockQuote] {
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: gb18030)
        else { return [:] }
        var quotes: [String: StockQuote] = [:]
        for line in text.split(separator: ";") {
            let pair = line.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "=\"")
            guard pair.count == 2, pair[1].hasSuffix("\""),
                  let id = secids.first(where: { "v_" + tencentSymbol($0) == pair[0] }) else { continue }
            let fields = pair[1].dropLast().components(separatedBy: "~")
            guard fields.count > 32, !fields[1].isEmpty, fields[2] == String(id.suffix(6)),
                  let latest = number(fields[3]), latest > 0,
                  let change = number(fields[31]), let percent = number(fields[32]) else { continue }
            quotes[id] = StockQuote(
                secid: id, code: fields[2], name: String(fields[1].prefix(32)), latest: latest,
                change: change, changePercent: percent, volume: number(fields[6]),
                amount: nil, fetchedAt: fetchedAt, source: .tencent
            )
        }
        return quotes
    }
}

// 请求切换和取消都在主队列处理，避免旧配置的回调启动补查。
final class StockRefreshRequest {
    private let client: EastMoneyMarketClient
    private var task: HTTPDataTasking?
    private var cancelled = false

    init(client: EastMoneyMarketClient) {
        self.client = client
    }

    func cancel() {
        cancelled = true
        task?.cancel()
        task = nil
    }

    func start(secids: [String], completion: @escaping ([String: StockQuote]) -> Void) {
        load(secids: secids, source: .eastMoney) { [weak self] primary in
            let missing = secids.filter { primary[$0] == nil }
            guard !missing.isEmpty else { return completion(primary) }
            self?.load(secids: missing, source: .tencent) { backup in
                completion(primary.merging(backup) { current, _ in current })
            }
        }
    }

    private func load(
        secids: [String], source: StockQuoteSource,
        completion: @escaping ([String: StockQuote]) -> Void
    ) {
        task = client.fetchBatch(secids: secids, source: source) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.cancelled else { return }
                self.task = nil
                switch result {
                case .success(let quotes): completion(quotes)
                case .failure(let error):
                    fputs("stock-market: \(source.rawValue) \(error.localizedDescription)\n", stderr)
                    completion([:])
                }
            }
        }
    }
}

struct StockQuoteCacheSnapshot: Equatable {
    let savedAt: Date
    let quotes: [StockQuote]
}

final class StockQuoteCache {
    static let maximumBytes = 64 * 1024

    private struct Payload: Codable {
        let version: Int
        let savedAt: Date
        let quotes: [StockQuote]
    }

    private let fileURL: URL
    private let fileManager: FileManager

    init(
        fileURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        self.fileURL = fileURL ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Caches/\(defaultBundleIdentifier)/stock-quotes.json"
            )
    }

    func load(allowedSecIDs: Set<String>) -> StockQuoteCacheSnapshot? {
        guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let values = try fileURL.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey]
            )
            guard values.isRegularFile == true,
                  let size = values.fileSize,
                  size <= Self.maximumBytes
            else {
                fputs("stock-cache: 文件超过 64 KiB 或不是普通文件，已忽略\n", stderr)
                return nil
            }
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let data = try handle.read(
                upToCount: Self.maximumBytes + 1
            ) ?? Data()
            guard data.count <= Self.maximumBytes else {
                fputs("stock-cache: 文件超过 64 KiB，已忽略\n", stderr)
                return nil
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let payload = try decoder.decode(Payload.self, from: data)
            guard payload.version == 1, payload.quotes.count <= maximumVisibleStockRows else {
                fputs("stock-cache: 快照版本或条目数量无效，已忽略\n", stderr)
                return nil
            }
            let quotes = payload.quotes.filter {
                allowedSecIDs.contains($0.secid)
            }
            if quotes.count != payload.quotes.count {
                fputs("stock-cache: 包含当前配置之外的条目，已忽略\n", stderr)
            }
            return StockQuoteCacheSnapshot(
                savedAt: payload.savedAt,
                quotes: quotes
            )
        } catch {
            fputs("stock-cache: 无法读取，已忽略：\(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    func save(quotes: [StockQuote], savedAt: Date = Date()) throws {
        guard quotes.count <= maximumVisibleStockRows else {
            throw PanelConfigurationValidationError(
                path: "stock-cache.quotes",
                reason: "最多保存 \(maximumVisibleStockRows) 项"
            )
        }
        let payload = Payload(version: 1, savedAt: savedAt, quotes: quotes)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        guard data.count <= Self.maximumBytes else {
            throw EastMoneyMarketClientError.responseTooLarge("stock-cache")
        }
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }
}

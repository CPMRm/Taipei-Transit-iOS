import Foundation
import CoreLocation

/// 全域請求節流：公車（APIClient）與捷運/YouBike（TransitAPI）共用，
/// 最多同時 2 個請求打 TDX，其餘排隊，避免自己打自己撞瞬間限流。
/// 搜尋走高優先插隊（已在飛的請求不搶佔，靠呼叫端取消背景載入騰出名額）。
/// 排隊中被取消的請求會移出佇列並丟 CancellationError，不會卡住後面的人。
enum RequestPriority: Int {
    case high = 0    // 使用者搜尋
    case normal = 1  // ETA / 下一班 / 車數等即時資料
    case low = 2     // 附近站牌 / 通告 / 方向推導等背景載入
}

actor RequestGate {
    static let shared = RequestGate(limit: 2)

    private let limit: Int
    private var available: Int
    private var waiters: [(id: UUID, priority: Int,
                           continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = limit
        self.available = limit
    }

    func acquire(priority: RequestPriority) async throws {
        if available > 0 && waiters.isEmpty {
            available -= 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id: id, priority: priority.rawValue,
                                    continuation: continuation))
                    // 高優先排前面，同優先先到先處理
                    waiters.sort { $0.priority < $1.priority }
                }
            }
        } onCancel: {
            Task { await self.removeWaiter(id: id) }
        }
    }

    private func removeWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    func release() {
        if waiters.isEmpty {
            available = min(available + 1, limit)
        } else {
            // 名額直接交給排隊第一位，available 不變
            let next = waiters.removeFirst()
            next.continuation.resume()
        }
    }
}

/// 公車 API：透過既有 Cloudflare Worker（transit-bus-api-tw，App 專用金鑰）proxy 呼叫 TDX。
/// 即時資料（ETA／車輛）不快取，每次顯示／刷新都真的打 API；
/// 快取只用在靜態資料（路線／站序／班表）並設 TTL。
/// Worker 目前只回 CORS header、不擋無 Origin 的請求，原生 App 不受 CORS 限制可直接呼叫；
/// 仍帶自訂 header 預留日後 Worker 端識別 / 放行 App 流量用。
struct APIClient {
    static let shared = APIClient()
    private let baseURL = "https://transit-bus-api-tw.rmcpmstore.workers.dev/api/bus"

    enum APIError: LocalizedError {
        case badURL
        case timeout
        case http(Int)
        var errorDescription: String? {
            switch self {
            case .badURL: return "請求網址錯誤"
            case .timeout: return "資料來源忙碌，請稍後再試"
            case .http(let code) where code == 429:
                return "資料來源忙碌中，已自動重試仍無回應，請稍候再試"
            case .http(let code) where (500..<600).contains(code):
                return "伺服器暫時無法回應，已自動重試，請稍候再試"
            case .http(let code): return "伺服器回應錯誤（HTTP \(code)），請稍後再試"
            }
        }
    }

    // MARK: 靜態資料 in-memory 快取（只存成功回應，失敗不進快取、重試會真的重打）

    private struct CacheEntry {
        let data: Data
        let expiresAt: Date
    }

    private static var cache: [String: CacheEntry] = [:]
    private static let cacheLock = NSLock()

    /// 靜態資源快取秒數；即時資料（ETA／車輛）不快取。
    private static func cacheTTL(resource: String) -> TimeInterval? {
        switch resource {
        case "Route", "DisplayStopOfRoute", "Shape", "Schedule":
            return 30 * 60
        case "Alert":
            return 10 * 60
        default:
            return nil
        }
    }

    private static func cachedData(for key: String) -> Data? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let entry = cache[key] else { return nil }
        if entry.expiresAt <= Date() {
            cache.removeValue(forKey: key)
            return nil
        }
        return entry.data
    }

    private static func storeCache(_ data: Data, for key: String, ttl: TimeInterval) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        cache[key] = CacheEntry(data: data, expiresAt: Date().addingTimeInterval(ttl))
    }

    /// 所有公車請求都經過 RequestGate 節流（與捷運/YouBike 共用上限 2）。
    /// 每次嘗試才佔名額，退避等待時釋放，不擋其他請求；
    /// 快取命中不佔名額。搜尋由呼叫端傳 high 優先、8 秒 timeout、重試 1 次。
    private func fetch<T: Decodable>(_ type: [T].Type, resource: String, city: City,
                                     filter: String?, spatial: String? = nil,
                                     select: String? = nil,
                                     priority: RequestPriority = .normal,
                                     timeout: TimeInterval = 15,
                                     maxRetries: Int = 1) async throws -> [T] {
        var urlString = "\(baseURL)/\(resource)/City/\(city.rawValue)?$format=JSON"
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        if let filter {
            let encoded = filter.addingPercentEncoding(withAllowedCharacters: allowed) ?? filter
            urlString += "&$filter=\(encoded)"
        }
        if let spatial {
            let encoded = spatial.addingPercentEncoding(withAllowedCharacters: allowed) ?? spatial
            urlString += "&$spatialFilter=\(encoded)"
        }
        if let select {
            let encoded = select.addingPercentEncoding(withAllowedCharacters: allowed) ?? select
            urlString += "&$select=\(encoded)"
        }
        guard let url = URL(string: urlString) else { throw APIError.badURL }

        // 靜態資料快取命中直接解碼，不打網路、不佔節流名額
        let ttl = Self.cacheTTL(resource: resource)
        if ttl != nil, let cached = Self.cachedData(for: urlString) {
            return try JSONDecoder().decode([T].self, from: cached)
        }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ios/1.0", forHTTPHeaderField: "X-TaipeiTransit-Client")
        request.timeoutInterval = timeout

        // 429（TDX rate limit）與 5xx 自動重試，指數退避＋抖動；
        // 有 Retry-After 就照它等（上限 5 秒，避免搜尋轉圈太久）。其他 4xx 不重試。
        var attempt = 0
        while true {
            try Task.checkCancellation()
            try await RequestGate.shared.acquire(priority: priority)
            let outcome: Result<(Data, URLResponse), Error>
            do {
                outcome = .success(try await URLSession.shared.data(for: request))
            } catch {
                outcome = .failure(error)
            }
            await RequestGate.shared.release()

            switch outcome {
            case .failure(let error):
                if error is CancellationError { throw error }
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    throw CancellationError()
                }
                if let urlError = error as? URLError, urlError.code == .timedOut {
                    throw APIError.timeout
                }
                throw error
            case .success(let (data, response)):
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
                if (200..<300).contains(statusCode) {
                    if let ttl {
                        Self.storeCache(data, for: urlString, ttl: ttl)
                    }
                    return try JSONDecoder().decode([T].self, from: data)
                }
                let retryable = statusCode == 429 || (500..<600).contains(statusCode)
                guard retryable, attempt < maxRetries else {
                    throw APIError.http(statusCode)
                }
                attempt += 1
                let backoff = pow(2.0, Double(attempt - 1)) // 1s / 2s
                let jitter = Double.random(in: 0...0.5)
                var delay = backoff + jitter
                if let http = response as? HTTPURLResponse,
                   let retryAfter = Self.retryAfterSeconds(from: http) {
                    delay = min(max(retryAfter, 0.5), 5)
                }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private static func retryAfterSeconds(from response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) {
            return seconds
        }
        // HTTP-date 形式
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: value) {
            return max(date.timeIntervalSinceNow, 0)
        }
        return nil
    }

    private func exactFilter(_ routeName: String) -> String {
        "RouteName/Zh_tw eq '\(routeName.replacingOccurrences(of: "'", with: ""))'"
    }

    // MARK: 路線搜尋（Route 端點輕量欄位，精準優先，查無再 contains 模糊，與網站一致）
    // 不再用 DisplayStopOfRoute contains 抓全部站序：payload 大又慢、
    // 容易逾時或撞 TDX 瞬間限流。選定路線後路線頁才查站序。

    private static let routeSearchSelect =
        "RouteUID,RouteName,DepartureStopNameZh,DestinationStopNameZh,SubRoutes"

    // MARK: 搜尋結果快取（in-memory 10 分鐘 + 磁碟 24 小時；只存路線清單，ETA 仍即時抓）

    private struct SearchCacheEntry {
        var results: [RouteSummary]
        var expiresAt: Date
    }
    private static var searchCache: [String: SearchCacheEntry] = [:]

    /// 磁碟快取格式：重開 App 後搜過的關鍵字直接秒出，不用再打 API。
    private struct DiskSearchEntry: Codable {
        var results: [RouteSummary]
        var savedAt: Date
    }
    private static let diskSearchCacheKey = "cache.routeSearch.v1"
    private static let diskSearchCacheTTL: TimeInterval = 24 * 60 * 60
    private static let diskSearchCacheLimit = 60

    private static func cachedSearch(for keyword: String) -> [RouteSummary]? {
        cacheLock.lock()
        if let entry = searchCache[keyword] {
            if entry.expiresAt > Date() {
                cacheLock.unlock()
                return entry.results
            }
            searchCache.removeValue(forKey: keyword)
        }
        cacheLock.unlock()
        // in-memory 沒有就看磁碟（24 小時內），命中順便回填 in-memory
        guard let disk = diskSearchCache()[keyword],
              Date().timeIntervalSince(disk.savedAt) < diskSearchCacheTTL,
              !disk.results.isEmpty else { return nil }
        cacheLock.lock()
        searchCache[keyword] = SearchCacheEntry(
            results: disk.results, expiresAt: Date().addingTimeInterval(10 * 60))
        cacheLock.unlock()
        return disk.results
    }

    private static func diskSearchCache() -> [String: DiskSearchEntry] {
        guard let data = UserDefaults.standard.data(forKey: diskSearchCacheKey),
              let decoded = try? JSONDecoder().decode(
                [String: DiskSearchEntry].self, from: data) else { return [:] }
        return decoded
    }

    private static func storeSearchCache(_ results: [RouteSummary], for keyword: String) {
        guard !results.isEmpty else { return }
        cacheLock.lock()
        searchCache[keyword] = SearchCacheEntry(
            results: results, expiresAt: Date().addingTimeInterval(10 * 60))
        cacheLock.unlock()
        var disk = diskSearchCache()
        disk[keyword] = DiskSearchEntry(results: results, savedAt: Date())
        // 只留最近 60 個關鍵字，避免 UserDefaults 無限長大
        if disk.count > diskSearchCacheLimit {
            let sorted = disk.sorted { $0.value.savedAt > $1.value.savedAt }
            disk = Dictionary(uniqueKeysWithValues:
                sorted.prefix(diskSearchCacheLimit).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(disk) {
            UserDefaults.standard.set(data, forKey: diskSearchCacheKey)
        }
    }

    /// 路線搜尋：高優先進節流佇列、單請求 8 秒 timeout 重試 1 次、
    /// 整體 10 秒收斂（逾時丟 APIError.timeout，不無限轉圈）。
    /// 雙市哪邊先回就先用 onPartial 顯示哪邊，另一邊回來再合併；
    /// 分類 chips 走同一條路。完整成功才進搜尋快取。
    func searchRoutes(keyword: String,
                      onPartial: (@MainActor @Sendable ([RouteSummary]) -> Void)? = nil)
        async throws -> [RouteSummary] {
        let trimmed = RouteSearch.normalize(keyword)
        guard !trimmed.isEmpty else { return [] }
        if let cached = Self.cachedSearch(for: trimmed) {
            await onPartial?(cached)
            return cached
        }
        // 整體 deadline：搜尋本體與 10 秒計時競速，逾時取消本體
        //（已顯示的部分結果由呼叫端保留，不會被蓋掉）
        return try await withThrowingTaskGroup(of: [RouteSummary].self) { group in
            group.addTask {
                try await self.performSearch(trimmed: trimmed, onPartial: onPartial)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                throw APIError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return [] }
            return first
        }
    }

    private func performSearch(trimmed: String,
                               onPartial: (@MainActor @Sendable ([RouteSummary]) -> Void)?)
        async throws -> [RouteSummary] {
        // 跳蛙特例：內建名單先顯示，contains 查得到的（853跳蛙/939跳蛙）再合併；
        // 查詢失敗也不擋，內建名單照樣顯示
        if trimmed == "跳蛙" {
            var results = RouteSearch.jumpFrogSummaries
            await onPartial?(results)
            let found = await routeSearchPhase(
                filter: "contains(RouteName/Zh_tw, '跳蛙')", keyword: trimmed,
                base: results, onPartial: onPartial)
            results = found.summaries
            if !found.hadError {
                Self.storeSearchCache(results, for: trimmed)
            }
            return results
        }

        // 精準搜尋任一邊先回命中就提前結束、取消另一邊，不等雙市都回來才停轉圈
        let exact = await routeSearchPhase(
            filter: exactFilter(trimmed), keyword: trimmed,
            base: [], onPartial: onPartial, stopOnExactHit: true)
        var results = exact.summaries
        var hadError = exact.hadError

        if results.isEmpty {
            let fuzzyFilter =
                "contains(RouteName/Zh_tw, '\(trimmed.replacingOccurrences(of: "'", with: ""))')"
            let fuzzy = await routeSearchPhase(
                filter: fuzzyFilter, keyword: trimmed,
                base: [], onPartial: onPartial)
            results = Array(fuzzy.summaries.sorted {
                if $0.routeName.count != $1.routeName.count {
                    return $0.routeName.count < $1.routeName.count
                }
                return $0.routeName.localizedStandardCompare($1.routeName) == .orderedAscending
            }.prefix(60))
            hadError = hadError || fuzzy.hadError
            if !results.isEmpty {
                await onPartial?(results)
            }
        }

        // 兩市都查不到且有查詢錯誤：是資料來源忙碌，不是真的找不到
        if results.isEmpty && hadError {
            throw APIError.http(502)
        }

        let sorted = Self.sortSearchResults(results, keyword: trimmed)
        // 提前結束的結果可能缺另一市同名路線，不進快取，避免之後永遠少一邊
        if !hadError && !exact.earlyExit {
            Self.storeSearchCache(sorted, for: trimmed)
        }
        return sorted
    }

    private static func sortSearchResults(_ results: [RouteSummary],
                                          keyword: String) -> [RouteSummary] {
        results.sorted {
            if $0.routeName == keyword && $1.routeName != keyword { return true }
            if $1.routeName == keyword && $0.routeName != keyword { return false }
            return $0.routeName.localizedStandardCompare($1.routeName) == .orderedAscending
        }
    }

    /// 雙市查 Route（高優先、8 秒、重試 1 次）：哪邊先回就先合併顯示，
    /// 單一縣市失敗不擋另一邊，以 hadError 標記。
    /// stopOnExactHit（精準搜尋）：任一邊先回精準命中就取消另一邊、立即結束，
    /// earlyExit 標記結果可能缺另一市同名路線（呼叫端不進快取）。
    private func routeSearchPhase(
        filter: String, keyword: String, base: [RouteSummary],
        onPartial: (@MainActor @Sendable ([RouteSummary]) -> Void)?,
        stopOnExactHit: Bool = false
    ) async -> (summaries: [RouteSummary], hadError: Bool, earlyExit: Bool) {
        var merged = base
        var seen = Set(base.map { $0.id })
        var hadError = false
        var earlyExit = false
        await withTaskGroup(of: (City, [RouteEntry]?).self) { group in
            for city in City.allCases {
                group.addTask {
                    let entries = try? await self.fetch(
                        [RouteEntry].self, resource: "Route", city: city,
                        filter: filter, select: Self.routeSearchSelect,
                        priority: .high, timeout: 8, maxRetries: 1)
                    return (city, entries)
                }
            }
            for await (city, entries) in group {
                guard let entries else {
                    hadError = true
                    continue
                }
                let summaries = summarize(entries, city: city)
                for summary in summaries where seen.insert(summary.id).inserted {
                    merged.append(summary)
                }
                if !merged.isEmpty {
                    await onPartial?(Self.sortSearchResults(merged, keyword: keyword))
                }
                if stopOnExactHit,
                   summaries.contains(where: { $0.routeName == keyword }) {
                    earlyExit = true
                    hadError = false
                    group.cancelAll()
                    break
                }
            }
        }
        return (merged, hadError, earlyExit)
    }

    /// Route 結果轉摘要：起訖取 Departure/DestinationStopNameZh，
    /// 缺值時由路線名拆；同縣市同名去重
    private func summarize(_ entries: [RouteEntry], city: City) -> [RouteSummary] {
        var seen = Set<String>()
        var summaries: [RouteSummary] = []
        for entry in entries {
            guard let name = entry.RouteName?.text, !name.isEmpty,
                  seen.insert(name).inserted else { continue }
            let ends = RouteSearch.terminals(for: name)
            summaries.append(RouteSummary(
                routeName: name,
                cityRaw: city.rawValue,
                departure: entry.DepartureStopNameZh ?? ends.departure,
                destination: entry.DestinationStopNameZh ?? ends.destination
            ))
        }
        return summaries
    }

    // MARK: 路線頁資料

    func stopsOfRoute(routeName: String, city: City,
                      priority: RequestPriority = .normal) async throws -> [StopsOfRoute] {
        try await fetch([StopsOfRoute].self, resource: "DisplayStopOfRoute",
                        city: city, filter: exactFilter(routeName),
                        priority: priority,
                        timeout: priority == .low ? 10 : 15,
                        maxRetries: 1)
    }

    // 即時資料 App 端共用快取 60 秒：通勤卡、首頁、路線頁同路線同城市
    // 60 秒內只打一次 Worker（TDX 免費每把金鑰每分鐘只允許 5 次）。
    // ETA 回傳時依快取年齡扣掉 EstimateTime，顯示不會倒退。
    private struct LiveCacheEntry<T> {
        let value: [T]
        let fetchedAt: Date
    }
    private static var etaCache: [String: LiveCacheEntry<ETAEntry>] = [:]
    private static var vehicleCache: [String: LiveCacheEntry<VehiclePosition>] = [:]
    private static let liveCacheTTL: TimeInterval = 60

    func eta(routeName: String, city: City) async throws -> [ETAEntry] {
        let key = "\(city.rawValue)|\(routeName)"
        Self.cacheLock.lock()
        let cached = Self.etaCache[key]
        Self.cacheLock.unlock()
        if let cached {
            let age = Date().timeIntervalSince(cached.fetchedAt)
            if age < Self.liveCacheTTL {
                return cached.value.map { entry in
                    var adjusted = entry
                    if let seconds = adjusted.EstimateTime {
                        adjusted.EstimateTime = max(0, seconds - Int(age))
                    }
                    return adjusted
                }
            }
        }
        // Worker 已做 429 退避重試，App 端最多再重試 1 次，避免放大
        let entries = try await fetch([ETAEntry].self, resource: "EstimatedTimeOfArrival",
                                      city: city, filter: exactFilter(routeName),
                                      maxRetries: 1)
        Self.cacheLock.lock()
        Self.etaCache[key] = LiveCacheEntry(value: entries, fetchedAt: Date())
        Self.cacheLock.unlock()
        return entries
    }

    func vehicles(routeName: String, city: City) async throws -> [VehiclePosition] {
        let key = "\(city.rawValue)|\(routeName)"
        Self.cacheLock.lock()
        let cached = Self.vehicleCache[key]
        Self.cacheLock.unlock()
        if let cached, Date().timeIntervalSince(cached.fetchedAt) < Self.liveCacheTTL {
            return cached.value
        }
        let entries = try await fetch([VehiclePosition].self, resource: "RealTimeByFrequency",
                                      city: city, filter: exactFilter(routeName),
                                      maxRetries: 1)
        Self.cacheLock.lock()
        Self.vehicleCache[key] = LiveCacheEntry(value: entries, fetchedAt: Date())
        Self.cacheLock.unlock()
        return entries
    }

    func shapes(routeName: String, city: City) async throws -> [ShapeEntry] {
        try await fetch([ShapeEntry].self, resource: "Shape",
                        city: city, filter: exactFilter(routeName))
    }

    func alerts(city: City) async throws -> [AlertEntry] {
        // Alert 無路線欄位可篩，查全市公告後依 Scope 比對（與網站一致）
        try await fetch([AlertEntry].self, resource: "Alert", city: city, filter: nil,
                        priority: .low, timeout: 10, maxRetries: 1)
    }

    func schedules(routeName: String, city: City) async throws -> [ScheduleEntry] {
        try await fetch([ScheduleEntry].self, resource: "Schedule",
                        city: city, filter: exactFilter(routeName))
    }

    // MARK: 附近站牌 / 站牌看板

    /// 附近站位：臺北＋新北循序查（低優先，不跟搜尋搶名額），
    /// 一邊成功就先用 onPartial 顯示合併結果，另一邊回來再合併；
    /// 單一縣市失敗不擋另一邊，兩邊都失敗才丟錯。
    /// Worker 只允許 Station/Stop 帶 $spatialFilter=nearby(lat, lon, 半徑公尺)。
    func nearbyStations(latitude: Double, longitude: Double, radius: Int,
                        onPartial: (@MainActor @Sendable ([NearbyStation]) -> Void)? = nil)
        async throws -> [NearbyStation] {
        let spatial = String(format: "nearby(%.6f, %.6f, %d)", latitude, longitude, radius)
        let origin = CLLocation(latitude: latitude, longitude: longitude)
        var collected: [(entries: [StationEntry], city: City)] = []
        var lastError: Error?
        for city in City.allCases {
            do {
                let entries = try await fetch([StationEntry].self, resource: "Station",
                                              city: city, filter: nil, spatial: spatial,
                                              priority: .low, timeout: 10, maxRetries: 1)
                collected.append((entries, city))
                let merged = Self.mergeNearbyStations(collected, origin: origin)
                if !merged.isEmpty {
                    await onPartial?(merged)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
        }
        guard !collected.isEmpty else {
            throw lastError ?? APIError.http(502)
        }
        return Self.mergeNearbyStations(collected, origin: origin)
    }

    /// 附近站牌合併：跨市同一實體站牌（StationID 相同、路線不同，
    /// 如福德里臺北 651／新北 667）合併成一列、路線與站牌全保留，依距離排序。
    private static func mergeNearbyStations(
        _ collected: [(entries: [StationEntry], city: City)],
        origin: CLLocation
    ) -> [NearbyStation] {
        var merged: [NearbyStation] = []
        for (entries, city) in collected {
            for entry in entries {
                guard let name = entry.StationName?.text, !name.isEmpty,
                      let coordinate = entry.StationPosition?.coordinate else { continue }
                let distance = origin.distance(
                    from: CLLocation(latitude: coordinate.latitude,
                                     longitude: coordinate.longitude))
                var taggedStops = entry.Stops ?? []
                for index in taggedStops.indices {
                    taggedStops[index].sourceCityRaw = city.rawValue
                }
                merged.append(NearbyStation(
                    stationID: entry.StationID ?? name,
                    name: name,
                    cityRaw: city.rawValue,
                    cityRaws: [city.rawValue],
                    distance: distance,
                    stops: taggedStops,
                    address: entry.StationAddress
                ))
            }
        }
        var byStationID: [String: NearbyStation] = [:]
        for station in merged.sorted(by: { $0.distance < $1.distance }) {
            if var existing = byStationID[station.stationID] {
                for raw in station.cityRaws where !existing.cityRaws.contains(raw) {
                    existing.cityRaws.append(raw)
                }
                var seenStops = Set(existing.stops.map {
                    "\($0.sourceCityRaw ?? "")|\($0.StopID ?? "")|\($0.RouteName?.text ?? "")"
                })
                for stop in station.stops {
                    let key = "\(stop.sourceCityRaw ?? "")|\(stop.StopID ?? "")|\(stop.RouteName?.text ?? "")"
                    if seenStops.insert(key).inserted {
                        existing.stops.append(stop)
                    }
                }
                if existing.address?.isEmpty != false {
                    existing.address = station.address
                }
                existing.distance = min(existing.distance, station.distance)
                byStationID[station.stationID] = existing
            } else {
                byStationID[station.stationID] = station
            }
        }
        return byStationID.values.sorted { $0.distance < $1.distance }
    }

    /// 站牌方向標示「往<終點>」：取經過路線（至多前兩條）查站序，
    /// 找包含本站 StopUID/StopID 的方向，該方向最後一站即終點。
    /// 站序有 30 分鐘快取；依序查不並發，避免打爆 API。
    /// 推導不到（查無/429 重試後仍失敗）回 nil，呼叫端退回顯示地址。
    func directionLabel(for station: NearbyStation) async -> String? {
        // 候選路線：去重（路線名＋來源城市），保留站牌 Stops 的原始順序，至多兩條
        var seen = Set<String>()
        var candidates: [(routeName: String, city: City)] = []
        for stop in station.stops {
            guard let routeName = stop.RouteName?.text, !routeName.isEmpty else { continue }
            let city = City(rawValue: stop.sourceCityRaw ?? station.cityRaw) ?? station.city
            if seen.insert("\(city.rawValue)|\(routeName)").inserted {
                candidates.append((routeName, city))
                if candidates.count == 2 { break }
            }
        }

        var terminals: [String] = []
        for candidate in candidates {
            // 本站在這條路線上的站牌識別（同路線可能不只一筆）
            let stationStops = station.stops.filter {
                $0.RouteName?.text == candidate.routeName
                    && ($0.sourceCityRaw ?? station.cityRaw) == candidate.city.rawValue
            }
            let stopUIDs = Set(stationStops.compactMap { $0.StopUID }.filter { !$0.isEmpty })
            let stopIDs = Set(stationStops.compactMap { $0.StopID }.filter { !$0.isEmpty })
            guard !stopUIDs.isEmpty || !stopIDs.isEmpty else { continue }

            guard let entries = try? await stopsOfRoute(routeName: candidate.routeName,
                                                        city: candidate.city,
                                                        priority: .low) else {
                continue // 失敗靜默跳過，退回地址
            }
            for entry in entries {
                let stops = (entry.Stops ?? []).sorted { $0.sequence < $1.sequence }
                let containsStation = stops.contains { stop in
                    if let uid = stop.StopUID, stopUIDs.contains(uid) { return true }
                    if let id = stop.StopID, stopIDs.contains(id) { return true }
                    return false
                }
                if containsStation, let terminal = stops.last?.name, !terminal.isEmpty {
                    if !terminals.contains(terminal) {
                        terminals.append(terminal)
                    }
                    break
                }
            }
        }

        guard !terminals.isEmpty else { return nil }
        let label = terminals.map { "往\($0)" }.joined(separator: "／")
        // 還有沒查的路線且只推導出一個終點時加「等」，避免誤以為全部同終點
        if terminals.count == 1 && station.routeNames.count > candidates.count {
            return label + " 等"
        }
        return label
    }

    /// 站牌看板：以站位的 StopID 逐一查 ETA（Worker 允許 StopID eq 篩選），
    /// 合併所有路線的到站資訊。單一 StopID 失敗就跳過。
    func etaForStation(_ station: NearbyStation) async -> [ETAEntry] {
        // 跨市合併站牌：每個 StopID 用它自己的來源城市查 ETA，再合併
        var seenPairs = Set<String>()
        var pairs: [(stopID: String, city: City)] = []
        for stop in station.stops {
            guard let stopID = stop.StopID, !stopID.isEmpty else { continue }
            let city = City(rawValue: stop.sourceCityRaw ?? station.cityRaw) ?? station.city
            if seenPairs.insert("\(city.rawValue)|\(stopID)").inserted {
                pairs.append((stopID, city))
            }
        }
        // TDX 免費每把金鑰每分鐘只允許 5 次：看板最多查 8 個 StopID、
        // 每批 2 個循序分批（Worker 端另有 60 秒快取承接重複刷新）
        let limited = Array(pairs.prefix(8))
        var all: [ETAEntry] = []
        for batchStart in stride(from: 0, to: limited.count, by: 2) {
            let batch = Array(limited[batchStart..<min(batchStart + 2, limited.count)])
            let batchResults = await withTaskGroup(of: [ETAEntry].self) { group in
                for pair in batch {
                    group.addTask {
                        let filter = "StopID eq '\(pair.stopID.replacingOccurrences(of: "'", with: ""))'"
                        var entries = (try? await self.fetch([ETAEntry].self,
                                                      resource: "EstimatedTimeOfArrival",
                                                      city: pair.city,
                                                      filter: filter)) ?? []
                        for index in entries.indices {
                            entries[index].sourceCityRaw = pair.city.rawValue
                        }
                        return entries
                    }
                }
                var collected: [[ETAEntry]] = []
                for await entries in group {
                    collected.append(entries)
                }
                return collected
            }
            for entries in batchResults {
                all.append(contentsOf: entries)
            }
        }
        return all
    }

    func vehicleInfo(plate: String, city: City) async throws -> VehicleInfo? {
        let filter = "PlateNumb eq '\(plate.replacingOccurrences(of: "'", with: ""))'"
        let results = try await fetch([VehicleInfo].self, resource: "Vehicle",
                                      city: city, filter: filter)
        return results.first
    }

    /// 設定頁「清除快取」：清掉靜態資料與搜尋結果快取（in-memory＋磁碟），下次查詢重新抓。
    static func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        searchCache.removeAll()
        etaCache.removeAll()
        vehicleCache.removeAll()
        cacheLock.unlock()
        UserDefaults.standard.removeObject(forKey: diskSearchCacheKey)
    }

    /// 連線預熱：App 啟動後背景對兩個 Worker 打 /health 建立 TLS 連線，
    /// 第一次搜尋/查詢不用等握手。失敗忽略、不擋 UI、不經節流閘門。
    static func prewarmConnections() {
        for urlString in ["https://transit-bus-api-tw.rmcpmstore.workers.dev/health",
                          "https://metro-bike-api-tw.rmcpmstore.workers.dev/health"] {
            guard let url = URL(string: urlString) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 5
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            Task.detached(priority: .background) {
                _ = try? await URLSession.shared.data(for: request)
            }
        }
    }

    /// 設定頁 API 連線狀態檢查（transit-bus-api-tw /health）
    func healthCheck() async -> Bool {
        guard let url = URL(string: "https://transit-bus-api-tw.rmcpmstore.workers.dev/health") else {
            return false
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}

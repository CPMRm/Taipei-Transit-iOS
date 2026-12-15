import Foundation
import CoreLocation

/// 公車 API：透過既有 Cloudflare Worker（bus-api-tw）proxy 呼叫 TDX。
/// 即時資料（ETA／車輛）不快取，每次顯示／刷新都真的打 API；
/// 快取只用在靜態資料（路線／站序／班表）並設 TTL。
/// Worker 目前只回 CORS header、不擋無 Origin 的請求，原生 App 不受 CORS 限制可直接呼叫；
/// 仍帶自訂 header 預留日後 Worker 端識別 / 放行 App 流量用。
struct APIClient {
    static let shared = APIClient()
    private let baseURL = "https://bus-api-tw.rmcpmstore.workers.dev/api/bus"

    enum APIError: LocalizedError {
        case badURL
        case http(Int)
        var errorDescription: String? {
            switch self {
            case .badURL: return "請求網址錯誤"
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

    private func fetch<T: Decodable>(_ type: [T].Type, resource: String, city: City,
                                     filter: String?, spatial: String? = nil,
                                     select: String? = nil) async throws -> [T] {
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

        // 靜態資料快取命中直接解碼，不打網路（搜尋抓過的站序進路線頁可重用）
        let ttl = Self.cacheTTL(resource: resource)
        if ttl != nil, let cached = Self.cachedData(for: urlString) {
            return try JSONDecoder().decode([T].self, from: cached)
        }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ios/1.0", forHTTPHeaderField: "X-TaipeiTransit-Client")
        request.timeoutInterval = 20

        // 429（TDX rate limit）與 5xx 自動重試最多 3 次，指數退避＋抖動；
        // 有 Retry-After 就照它等（上限 15 秒）。其他 4xx 不重試。
        let maxRetries = 3
        var attempt = 0
        while true {
            let (data, response) = try await URLSession.shared.data(for: request)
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
            let backoff = pow(2.0, Double(attempt - 1)) // 1s / 2s / 4s
            let jitter = Double.random(in: 0...0.5)
            var delay = backoff + jitter
            if let http = response as? HTTPURLResponse,
               let retryAfter = Self.retryAfterSeconds(from: http) {
                delay = min(max(retryAfter, 0.5), 15)
            }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            try Task.checkCancellation()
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

    func searchRoutes(keyword: String) async throws -> [RouteSummary] {
        let trimmed = RouteSearch.normalize(keyword)
        guard !trimmed.isEmpty else { return [] }

        // 跳蛙特例：內建名單為主，合併 contains 查得到的（853跳蛙/939跳蛙）去重；
        // 查詢失敗也不擋，內建名單照樣顯示
        if trimmed == "跳蛙" {
            var results = RouteSearch.jumpFrogSummaries
            var seen = Set(results.map { $0.id })
            let found = await routeEntriesBothCities(
                filter: "contains(RouteName/Zh_tw, '跳蛙')")
            for summary in found.summaries where seen.insert(summary.id).inserted {
                results.append(summary)
            }
            return results
        }

        let exact = await routeEntriesBothCities(filter: exactFilter(trimmed))
        var results = exact.summaries
        var hadError = exact.hadError

        if results.isEmpty {
            let fuzzyFilter =
                "contains(RouteName/Zh_tw, '\(trimmed.replacingOccurrences(of: "'", with: ""))')"
            let fuzzy = await routeEntriesBothCities(filter: fuzzyFilter)
            results = fuzzy.summaries
            hadError = hadError || fuzzy.hadError
            results = Array(results.sorted {
                if $0.routeName.count != $1.routeName.count {
                    return $0.routeName.count < $1.routeName.count
                }
                return $0.routeName.localizedStandardCompare($1.routeName) == .orderedAscending
            }.prefix(60))
        }

        // 兩市都查不到且有查詢錯誤：是資料來源忙碌，不是真的找不到
        if results.isEmpty && hadError {
            throw APIError.http(502)
        }

        return results.sorted {
            if $0.routeName == trimmed && $1.routeName != trimmed { return true }
            if $1.routeName == trimmed && $0.routeName != trimmed { return false }
            return $0.routeName.localizedStandardCompare($1.routeName) == .orderedAscending
        }
    }

    /// 雙市查 Route；單一縣市失敗不擋另一邊，以 hadError 標記
    private func routeEntriesBothCities(
        filter: String
    ) async -> (summaries: [RouteSummary], hadError: Bool) {
        let taipeiTask = Task {
            try? await fetch([RouteEntry].self, resource: "Route",
                             city: .taipei, filter: filter,
                             select: Self.routeSearchSelect)
        }
        let newTaipeiTask = Task {
            try? await fetch([RouteEntry].self, resource: "Route",
                             city: .newTaipei, filter: filter,
                             select: Self.routeSearchSelect)
        }
        let taipeiEntries = await taipeiTask.value
        let newTaipeiEntries = await newTaipeiTask.value
        let summaries = summarize(taipeiEntries ?? [], city: .taipei)
            + summarize(newTaipeiEntries ?? [], city: .newTaipei)
        return (summaries, taipeiEntries == nil || newTaipeiEntries == nil)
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

    func stopsOfRoute(routeName: String, city: City) async throws -> [StopsOfRoute] {
        try await fetch([StopsOfRoute].self, resource: "DisplayStopOfRoute",
                        city: city, filter: exactFilter(routeName))
    }

    func eta(routeName: String, city: City) async throws -> [ETAEntry] {
        try await fetch([ETAEntry].self, resource: "EstimatedTimeOfArrival",
                        city: city, filter: exactFilter(routeName))
    }

    func vehicles(routeName: String, city: City) async throws -> [VehiclePosition] {
        try await fetch([VehiclePosition].self, resource: "RealTimeByFrequency",
                        city: city, filter: exactFilter(routeName))
    }

    func shapes(routeName: String, city: City) async throws -> [ShapeEntry] {
        try await fetch([ShapeEntry].self, resource: "Shape",
                        city: city, filter: exactFilter(routeName))
    }

    func alerts(city: City) async throws -> [AlertEntry] {
        // Alert 無路線欄位可篩，查全市公告後依 Scope 比對（與網站一致）
        try await fetch([AlertEntry].self, resource: "Alert", city: city, filter: nil)
    }

    func schedules(routeName: String, city: City) async throws -> [ScheduleEntry] {
        try await fetch([ScheduleEntry].self, resource: "Schedule",
                        city: city, filter: exactFilter(routeName))
    }

    // MARK: 附近站牌 / 站牌看板

    /// 附近站位：臺北＋新北都查、合併依距離排序。
    /// Worker 只允許 Station/Stop 帶 $spatialFilter=nearby(lat, lon, 半徑公尺)。
    /// 單一縣市失敗不擋另一邊；兩邊都失敗才丟錯。
    func nearbyStations(latitude: Double, longitude: Double,
                        radius: Int) async throws -> [NearbyStation] {
        let spatial = String(format: "nearby(%.6f, %.6f, %d)", latitude, longitude, radius)
        async let taipei = fetch([StationEntry].self, resource: "Station",
                                 city: .taipei, filter: nil, spatial: spatial)
        async let newTaipei = fetch([StationEntry].self, resource: "Station",
                                    city: .newTaipei, filter: nil, spatial: spatial)
        let taipeiResult = try? await taipei
        let newTaipeiResult = try? await newTaipei
        guard taipeiResult != nil || newTaipeiResult != nil else {
            throw APIError.http(502)
        }
        let origin = CLLocation(latitude: latitude, longitude: longitude)
        var merged: [NearbyStation] = []
        for (entries, city) in [(taipeiResult ?? [], City.taipei),
                                (newTaipeiResult ?? [], City.newTaipei)] {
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
        // 跨市合併：同一實體站牌在臺北＋新北資料源 StationID 相同、路線不同
        // （如福德里：臺北 651、新北 667），合併成一列、路線與站牌全保留。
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
                                                        city: candidate.city) else {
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
        // 分批查詢（每批 8 個並發），避免一次大量請求觸發 TDX rate limit
        let limited = Array(pairs.prefix(40))
        var all: [ETAEntry] = []
        for batchStart in stride(from: 0, to: limited.count, by: 8) {
            let batch = Array(limited[batchStart..<min(batchStart + 8, limited.count)])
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

    /// 設定頁「清除快取」：清掉靜態資料 in-memory 快取，下次查詢重新抓。
    static func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    /// 設定頁 API 連線狀態檢查（bus-api-tw /health）
    func healthCheck() async -> Bool {
        guard let url = URL(string: "https://bus-api-tw.rmcpmstore.workers.dev/health") else {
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

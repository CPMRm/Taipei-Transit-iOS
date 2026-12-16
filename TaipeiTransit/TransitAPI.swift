import Foundation
import CoreLocation

// MARK: - 捷運 / YouBike API（metro-bike-api-tw Worker）
//
// 資料新鮮原則（Chang 要求「抓 API 比較穩」）：
// - 即時資料（LiveBoard 60 秒、通告 10 分鐘、YouBike 車數 60 秒）短快取，
//   TDX 免費每把金鑰每分鐘只允許 5 次，不能每次顯示都打 API；
//   YouBike 車數加 45 秒 in-memory 快取避免短時間重複打撞限流（設定頁清快取可清掉），
//   抓不到就丟錯給畫面顯示錯誤＋重試，不拿舊資料假裝最新（車數快取過期且重抓失敗時
//   才退回上一份並靠資料時間標示）。
// - 靜態資料（站名清單、路線、站序、時刻表、班距）快取並設 TTL。
// - 站名清單另外存一份到 UserDefaults：搜尋在本機即時比對、不逐字打 API，
//   打字搜尋不會撞限流；快取過期時重新抓，抓失敗先用舊清單並標示 stale。
// - 429 / 5xx 指數退避重試（一般最多 2 次、YouBike 車數最多 3 次，退避約 1/2/4 秒+抖動），
//   請求節制避免撞 TDX 限流。
// - 附近 YouBike 用 Station spatialFilter nearby 小 payload 查詢，不下載雙北全量站名清單；
//   全量清單只在使用者搜尋站名時才抓。Availability 的 spatialFilter 會讓 TDX 回 500，
//   車數一律用 StationUID 批次 filter 查。

enum MetroSystem: String, CaseIterable, Codable {
    case trtc = "TRTC"
    case ntmc = "NTMC"

    var displayName: String {
        switch self {
        case .trtc: return "臺北捷運"
        case .ntmc: return "新北捷運"
        }
    }

    var shortName: String {
        switch self {
        case .trtc: return "北捷"
        case .ntmc: return "新北捷運"
        }
    }
}

struct MetroName: Codable, Hashable {
    var Zh_tw: String?
    var En: String?
    var text: String { Zh_tw ?? En ?? "" }
}

struct MetroPosition: Codable, Hashable {
    var PositionLon: Double?
    var PositionLat: Double?
}

struct MetroStation: Identifiable, Hashable, Codable {
    var systemRaw: String
    var stationID: String
    var name: String
    var address: String?
    var latitude: Double?
    var longitude: Double?

    var system: MetroSystem { MetroSystem(rawValue: systemRaw) ?? .trtc }
    var id: String { "\(systemRaw)|\(stationID)" }
    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// 同名轉乘站合併呈現（一列），站頁內再切換各線站碼
struct MetroStationGroup: Identifiable, Hashable {
    var name: String
    var stations: [MetroStation]
    var id: String { name + "|" + stations.map { $0.id }.joined(separator: ",") }
}

struct MetroLine: Identifiable, Hashable, Codable {
    var systemRaw: String
    var lineID: String
    var name: String
    var colorHex: String?
    var id: String { "\(systemRaw)|\(lineID)" }
}

struct BikeStation: Identifiable, Hashable, Codable {
    var cityRaw: String
    var stationUID: String
    var stationID: String
    var name: String
    var address: String?
    var capacity: Int?
    var latitude: Double?
    var longitude: Double?

    var city: City { City(rawValue: cityRaw) ?? .taipei }
    var id: String { "\(cityRaw)|\(stationUID)" }
    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct BikeAvailability: Identifiable, Hashable {
    var stationUID: String
    var serviceStatus: Int?
    var rentBikes: Int?
    var returnBikes: Int?
    var generalBikes: Int?
    var electricBikes: Int?
    var updateTime: String?
    var id: String { stationUID }

    /// 狀態文字；lowThreshold 由設定「低車量提醒門檻」決定
    func statusText(lowThreshold: Int) -> String {
        switch serviceStatus ?? 1 {
        case 0: return "停止營運"
        case 2: return "暫停營運"
        default: break
        }
        let rent = rentBikes ?? 0
        let ret = returnBikes ?? 0
        if rent == 0 && ret == 0 { return "無車可借 · 無位可還" }
        if rent == 0 { return "沒車了" }
        if ret == 0 { return "滿站（無空位）" }
        if rent <= lowThreshold { return "車輛很少" }
        if ret <= lowThreshold { return "空位很少" }
        return "正常"
    }

    func isWarning(lowThreshold: Int) -> Bool {
        if (serviceStatus ?? 1) != 1 { return true }
        return (rentBikes ?? 0) <= lowThreshold || (returnBikes ?? 0) <= lowThreshold
    }
}

/// 附近 YouBike 一站（站點 + 距離 + 車數，車數可能因忙碌暫缺）
struct NearbyBikeItem: Identifiable {
    var station: BikeStation
    var distance: Double
    var availability: BikeAvailability?
    var id: String { station.id }
}

/// 附近 YouBike 載入結果：部分成功不整段失敗
struct NearbyBikeLoad {
    var items: [NearbyBikeItem] = []
    /// 雙市站點查詢都失敗（且無任何站點）才為 true
    var stationFetchFailed = false
    /// 其中一市站點查詢失敗（另一市正常）
    var partialStationFailure = false
    /// 站點有抓到、但車數查詢失敗（畫面列站點、車數顯示 --）
    var availabilityFailed = false
}

struct StationListResult<T> {
    var items: [T]
    /// true = 用的是過期快取（背景更新失敗），畫面要標示
    var isStale: Bool
}

// MARK: - 下一班

enum NextTrainSource: String {
    case liveBoard = "即時看板"
    case timetable = "時刻表推導"
    case headway = "班距推估"
}

struct NextTrain: Identifiable, Hashable {
    var lineID: String
    var destinationName: String
    var departureDate: Date?
    var waitMinutes: Int?
    var source: NextTrainSource
    var isArriving: Bool
    var isTomorrow: Bool
    /// 班距推估文字（無時刻表路線用），例「約每 4–7 分鐘一班」
    var headwayText: String?
    var id: String { "\(lineID)|\(destinationName)|\(departureDate?.timeIntervalSince1970 ?? 0)|\(source.rawValue)" }

    var timeText: String {
        if isArriving { return "列車進站中" }
        if let headwayText { return headwayText }
        guard let departureDate else { return "末班可能已過" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.timeZone = TimeZone(identifier: "Asia/Taipei")
        formatter.dateFormat = "HH:mm"
        let base = formatter.string(from: departureDate)
        if let waitMinutes {
            return "\(base)\(isTomorrow ? "（明日）" : "") · 約 \(waitMinutes) 分"
        }
        return base
    }
}

struct FirstLastRow: Identifiable, Hashable {
    var lineID: String
    var destinationName: String
    var firstTime: String?
    var lastTime: String?
    var id: String { "\(lineID)|\(destinationName)" }
}

struct MetroAlert: Identifiable, Hashable {
    var title: String
    var description: String
    var id: String { title + description }
}

// MARK: - TDX 原始回傳模型（欄位名與 TDX 一致）

private struct MetroStationEntry: Decodable {
    var StationID: String?
    var StationName: MetroName?
    var StationAddress: String?
    var StationPosition: MetroPosition?
}

private struct MetroLineEntry: Decodable {
    var LineID: String?
    var LineName: MetroName?
    var LineColor: String?
}

private struct StationOfLineEntry: Decodable {
    struct StationItem: Decodable {
        var Sequence: Int?
        var StationID: String?
        var StationName: MetroName?
    }
    var LineID: String?
    var Stations: [StationItem]?
}

private struct LiveBoardEntry: Decodable {
    var LineID: String?
    var StationID: String?
    var TripHeadSign: String?
    var DestinationStationName: MetroName?
    var EstimateTime: Int?
    var ServiceStatus: Int?
}

/// ServiceDay 星期欄位可能是 Bool 或 0/1，寬容解碼
private struct FlexibleBool: Decodable {
    var value: Bool?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let number = try? container.decode(Int.self) {
            value = number == 1
        } else {
            value = nil
        }
    }
}

private struct ServiceDayEntry: Decodable {
    var Sunday: FlexibleBool?
    var Monday: FlexibleBool?
    var Tuesday: FlexibleBool?
    var Wednesday: FlexibleBool?
    var Thursday: FlexibleBool?
    var Friday: FlexibleBool?
    var Saturday: FlexibleBool?
    var ServiceTag: String?

    func matches(weekday: Int) -> Bool {
        // weekday: 1=週日 ... 7=週六（Calendar 慣例）
        let flags = [Sunday, Monday, Tuesday, Wednesday, Thursday, Friday, Saturday]
        if weekday >= 1 && weekday <= 7, let flag = flags[weekday - 1]?.value {
            return flag
        }
        let tag = ServiceTag ?? ""
        if tag.contains("假日") || tag.lowercased().contains("holiday") {
            return weekday == 1 || weekday == 7
        }
        if tag.contains("平日") || tag.lowercased().contains("weekday") {
            return weekday >= 2 && weekday <= 6
        }
        return true
    }

    var isWeekdayOnly: Bool {
        let flags = [Sunday, Monday, Tuesday, Wednesday, Thursday, Friday, Saturday]
        if flags.contains(where: { $0?.value != nil }) {
            if Sunday?.value == true || Saturday?.value == true { return false }
            return [Monday, Tuesday, Wednesday, Thursday, Friday].contains { $0?.value == true }
        }
        return (ServiceTag ?? "").contains("平日")
    }
}

private struct TimetableEntry: Decodable {
    struct Trip: Decodable {
        var DepartureTime: String?
        var ArrivalTime: String?
    }
    var LineID: String?
    var StationID: String?
    var DestinationStaionID: String?   // TDX 真實拼法（少一個 t）
    var DestinationStationID: String?
    var DestinationStationName: MetroName?
    var Direction: Int?
    var ServiceDay: ServiceDayEntry?
    var Timetables: [Trip]?
}

private struct FirstLastEntry: Decodable {
    var LineID: String?
    var DestinationStationName: MetroName?
    var FirstTrainTime: String?
    var LastTrainTime: String?
}

private struct FrequencyEntry: Decodable {
    struct Headway: Decodable {
        var StartTime: String?
        var EndTime: String?
        var MinHeadwayMins: Int?
        var MaxHeadwayMins: Int?
    }
    var LineID: String?
    var ServiceDay: ServiceDayEntry?
    var Headways: [Headway]?
}

private struct MetroAlertEntry: Decodable {
    var Title: String?
    var Description: String?
    var Status: Int?
}

private struct MetroAlertWrapper: Decodable {
    var Alerts: [MetroAlertEntry]?
}

private struct BikeStationEntry: Decodable {
    var StationUID: String?
    var StationID: String?
    var StationName: MetroName?
    var StationAddress: MetroName?
    var BikesCapacity: Int?
    var StationPosition: MetroPosition?
}

private struct BikeAvailabilityEntry: Decodable {
    struct Detail: Decodable {
        var GeneralBikes: Int?
        var ElectricBikes: Int?
    }
    var StationUID: String?
    var ServiceStatus: Int?
    var AvailableRentBikes: Int?
    var AvailableReturnBikes: Int?
    var AvailableRentBikesDetail: Detail?
    var SrcUpdateTime: String?
}

// MARK: - Client

struct TransitAPI {
    static let shared = TransitAPI()
    private let baseURL = "https://metro-bike-api-tw.rmcpmstore.workers.dev/api"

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

    // 靜態資料 in-memory 快取（即時資料不進快取）
    private struct CacheEntry {
        let data: Data
        let expiresAt: Date
    }
    private static var cache: [String: CacheEntry] = [:]
    private static let cacheLock = NSLock()

    static func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        availabilityCache.removeAll()
        cacheLock.unlock()
        for key in ["cache.metroStations", "cache.metroStationsAt",
                    "cache.bikeStations.Taipei", "cache.bikeStations.TaipeiAt",
                    "cache.bikeStations.NewTaipei", "cache.bikeStations.NewTaipeiAt"] {
            UserDefaults.standard.removeObject(forKey: key)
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

    /// path 例 "/metro/Station/TRTC"；ttl nil = 即時資料不快取。
    /// 與公車共用 RequestGate 節流（同時最多 2 個）；每次嘗試才佔名額，
    /// 退避等待時釋放。快取命中不佔名額。
    private func fetchData(path: String, filter: String? = nil,
                           spatial: String? = nil, select: String? = nil,
                           ttl: TimeInterval?,
                           maxRetries: Int = 1,
                           priority: RequestPriority = .normal,
                           timeout: TimeInterval = 15) async throws -> Data {
        var urlString = "\(baseURL)\(path)?$format=JSON"
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        if let filter {
            urlString += "&$filter=\(filter.addingPercentEncoding(withAllowedCharacters: allowed) ?? filter)"
        }
        if let spatial {
            urlString += "&$spatialFilter=\(spatial.addingPercentEncoding(withAllowedCharacters: allowed) ?? spatial)"
        }
        // $select 只用在已 curl 實測 Worker 支援的 YouBike 端點（Station/Availability），
        // 減少 payload；其他端點不要加，避免被白名單擋 400。
        if let select {
            urlString += "&$select=\(select.addingPercentEncoding(withAllowedCharacters: allowed) ?? select)"
        }
        guard let url = URL(string: urlString) else { throw APIError.badURL }

        if ttl != nil, let cached = Self.cachedData(for: urlString) {
            return cached
        }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ios/1.0", forHTTPHeaderField: "X-TaipeiTransit-Client")
        request.timeoutInterval = timeout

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
                    return data
                }
                let retryable = statusCode == 429 || (500..<600).contains(statusCode)
                guard retryable, attempt < maxRetries else {
                    throw APIError.http(statusCode)
                }
                attempt += 1
                var delay = pow(2.0, Double(attempt - 1)) + Double.random(in: 0...0.5)
                if let http = response as? HTTPURLResponse,
                   let retryAfter = http.value(forHTTPHeaderField: "Retry-After"),
                   let seconds = TimeInterval(retryAfter.trimmingCharacters(in: .whitespaces)) {
                    delay = min(max(seconds, 0.5), 5)
                }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func fetch<T: Decodable>(_ type: [T].Type, path: String,
                                     filter: String? = nil, spatial: String? = nil,
                                     select: String? = nil,
                                     ttl: TimeInterval?,
                                     maxRetries: Int = 1,
                                     priority: RequestPriority = .normal,
                                     timeout: TimeInterval = 15) async throws -> [T] {
        let data = try await fetchData(path: path, filter: filter, spatial: spatial,
                                       select: select,
                                       ttl: ttl, maxRetries: maxRetries,
                                       priority: priority, timeout: timeout)
        return try JSONDecoder().decode([T].self, from: data)
    }

    /// YouBike 查詢只抓用到的欄位（已實測 $select 可用，減少 payload）
    private static let bikeStationSelect =
        "StationUID,StationID,StationName,StationPosition,StationAddress,BikesCapacity"
    private static let bikeAvailabilitySelect =
        "StationUID,ServiceStatus,AvailableRentBikes,AvailableReturnBikes,"
        + "AvailableRentBikesDetail,SrcUpdateTime"

    func healthCheck() async -> Bool {
        guard let url = URL(string: "https://metro-bike-api-tw.rmcpmstore.workers.dev/health") else {
            return false
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    // MARK: 捷運站名清單（本機搜尋用，磁碟快取 12 小時）

    private static let stationListTTL: TimeInterval = 12 * 60 * 60

    func metroStations(forceRefresh: Bool = false) async throws -> StationListResult<MetroStation> {
        let defaults = UserDefaults.standard
        let cached: [MetroStation]? = defaults.data(forKey: "cache.metroStations")
            .flatMap { try? JSONDecoder().decode([MetroStation].self, from: $0) }
        let cachedAt = defaults.object(forKey: "cache.metroStationsAt") as? Date
        if !forceRefresh, let cached, !cached.isEmpty, let cachedAt,
           Date().timeIntervalSince(cachedAt) < Self.stationListTTL {
            return StationListResult(items: cached, isStale: false)
        }
        var fetched: [MetroStation] = []
        var hadSuccess = false
        for system in MetroSystem.allCases {
            if let entries = try? await fetch([MetroStationEntry].self,
                                              path: "/metro/Station/\(system.rawValue)",
                                              ttl: 6 * 60 * 60) {
                hadSuccess = true
                fetched += entries.compactMap { entry in
                    guard let id = entry.StationID, let name = entry.StationName?.text,
                          !name.isEmpty else { return nil }
                    return MetroStation(systemRaw: system.rawValue, stationID: id,
                                        name: name, address: entry.StationAddress,
                                        latitude: entry.StationPosition?.PositionLat,
                                        longitude: entry.StationPosition?.PositionLon)
                }
            }
        }
        if hadSuccess && !fetched.isEmpty {
            if let data = try? JSONEncoder().encode(fetched) {
                defaults.set(data, forKey: "cache.metroStations")
                defaults.set(Date(), forKey: "cache.metroStationsAt")
            }
            return StationListResult(items: fetched, isStale: false)
        }
        // 更新失敗：有舊清單就先用舊清單搜尋並標示；完全沒快取才丟錯
        if let cached, !cached.isEmpty {
            return StationListResult(items: cached, isStale: true)
        }
        throw APIError.http(502)
    }

    /// 本機搜尋：同名轉乘站合併一列。關鍵字尾綴「站」容錯（板橋站 → 板橋）。
    static func searchMetro(_ stations: [MetroStation], keyword: String) -> [MetroStationGroup] {
        let query = keyword.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        var candidates = [query]
        if query.hasSuffix("站"), query.count > 1 {
            candidates.append(String(query.dropLast()))
        }
        let matched = stations.filter { station in
            let name = station.name.replacingOccurrences(of: "臺", with: "台")
            return candidates.contains {
                name.contains($0.replacingOccurrences(of: "臺", with: "台"))
            } || (name + "站").contains(query.replacingOccurrences(of: "臺", with: "台"))
        }
        return groupMetroStations(matched)
    }

    static func groupMetroStations(_ stations: [MetroStation]) -> [MetroStationGroup] {
        var byName: [String: [MetroStation]] = [:]
        var order: [String] = []
        for station in stations {
            if byName[station.name] == nil { order.append(station.name) }
            byName[station.name, default: []].append(station)
        }
        return order.map { MetroStationGroup(name: $0, stations: byName[$0] ?? []) }
    }

    func metroLines(system: MetroSystem) async throws -> [MetroLine] {
        let entries = try await fetch([MetroLineEntry].self,
                                      path: "/metro/Line/\(system.rawValue)",
                                      ttl: 6 * 60 * 60)
        return entries.compactMap { entry in
            guard let id = entry.LineID else { return nil }
            return MetroLine(systemRaw: system.rawValue, lineID: id,
                             name: entry.LineName?.text ?? id,
                             colorHex: entry.LineColor)
        }
    }

    /// 某站所屬路線（含官方線色小徽章用）
    func linesOfStation(system: MetroSystem, stationID: String) async -> [MetroLine] {
        async let linesTask = metroLines(system: system)
        async let solTask = fetch([StationOfLineEntry].self,
                                  path: "/metro/StationOfLine/\(system.rawValue)",
                                  ttl: 6 * 60 * 60)
        let lines = (try? await linesTask) ?? []
        let sol = (try? await solTask) ?? []
        let lineMap = Dictionary(uniqueKeysWithValues: lines.map { ($0.lineID, $0) })
        return sol
            .filter { entry in (entry.Stations ?? []).contains { $0.StationID == stationID } }
            .compactMap { entry in
                guard let lineID = entry.LineID else { return nil }
                return lineMap[lineID] ?? MetroLine(systemRaw: system.rawValue,
                                                    lineID: lineID, name: lineID,
                                                    colorHex: nil)
            }
    }

    /// 路線站序（點路線看站列表用）
    func stationsOfLine(system: MetroSystem, lineID: String,
                        allStations: [MetroStation]) async throws -> [MetroStation] {
        let sol = try await fetch([StationOfLineEntry].self,
                                  path: "/metro/StationOfLine/\(system.rawValue)",
                                  ttl: 6 * 60 * 60)
        let entry = sol.first { $0.LineID == lineID }
        let items = (entry?.Stations ?? []).sorted { ($0.Sequence ?? 0) < ($1.Sequence ?? 0) }
        let byID = Dictionary(uniqueKeysWithValues:
            allStations.filter { $0.systemRaw == system.rawValue }.map { ($0.stationID, $0) })
        return items.compactMap { item in
            guard let id = item.StationID else { return nil }
            if let known = byID[id] { return known }
            return MetroStation(systemRaw: system.rawValue, stationID: id,
                                name: item.StationName?.text ?? id, address: nil,
                                latitude: nil, longitude: nil)
        }
    }

    // MARK: 捷運下一班（三層：LiveBoard 進站中 → 時刻表 → 班距）

    func nextTrains(system: MetroSystem, stationID: String,
                    countPerDirection: Int) async throws -> [NextTrain] {
        // 主資料：站別時刻表（靜態快取）；LiveBoard 即時不快取、失敗不擋
        let timetable = try await fetch([TimetableEntry].self,
                                        path: "/metro/StationTimeTable/\(system.rawValue)",
                                        filter: "StationID eq '\(stationID)'",
                                        ttl: 6 * 60 * 60)
        var liveBoard: [LiveBoardEntry] = []
        if system == .trtc {
            liveBoard = (try? await fetch([LiveBoardEntry].self,
                                          path: "/metro/LiveBoard/TRTC",
                                          filter: "StationID eq '\(stationID)'",
                                          ttl: 60)) ?? []
        }

        let now = Date()
        let groups = groupTimetable(timetable).filter { directionVisibleToday($0.entries, now: now) }
        var results: [NextTrain] = []

        for group in groups {
            let arriving = liveBoard.first {
                ($0.EstimateTime ?? -1) == 0
                    && (($0.DestinationStationName?.text ?? "").contains(group.destinationName)
                        || ($0.TripHeadSign ?? "").contains(group.destinationName))
            }
            if arriving != nil {
                results.append(NextTrain(lineID: group.lineID,
                                         destinationName: group.destinationName,
                                         departureDate: now, waitMinutes: 0,
                                         source: .liveBoard, isArriving: true,
                                         isTomorrow: false, headwayText: nil))
            }
            let departures = upcomingDepartures(group.entries, now: now,
                                                limit: countPerDirection)
            for departure in departures {
                // 進站中那班與時刻表第一班重複時跳過，避免同班列兩次
                if arriving != nil, departure.waitMinutes <= 1 { continue }
                results.append(NextTrain(lineID: group.lineID,
                                         destinationName: group.destinationName,
                                         departureDate: departure.date,
                                         waitMinutes: departure.waitMinutes,
                                         source: .timetable, isArriving: false,
                                         isTomorrow: departure.isTomorrow,
                                         headwayText: nil))
            }
            if arriving == nil && departures.isEmpty {
                results.append(NextTrain(lineID: group.lineID,
                                         destinationName: group.destinationName,
                                         departureDate: nil, waitMinutes: nil,
                                         source: .timetable, isArriving: false,
                                         isTomorrow: false, headwayText: nil))
            }
        }

        // 無時刻表方向（文湖線等）：班距 fallback，誠實標示
        if groups.isEmpty {
            let lines = await linesOfStation(system: system, stationID: stationID)
            let frequency = (try? await fetch([FrequencyEntry].self,
                                              path: "/metro/Frequency/\(system.rawValue)",
                                              ttl: 12 * 60 * 60)) ?? []
            for line in lines {
                let arriving = liveBoard.first {
                    $0.LineID == line.lineID && ($0.EstimateTime ?? -1) == 0
                }
                if arriving != nil {
                    results.append(NextTrain(lineID: line.lineID,
                                             destinationName: arriving?.DestinationStationName?.text ?? "",
                                             departureDate: now, waitMinutes: 0,
                                             source: .liveBoard, isArriving: true,
                                             isTomorrow: false, headwayText: nil))
                    continue
                }
                let headway = currentHeadway(frequency.filter { $0.LineID == line.lineID },
                                             now: now)
                results.append(NextTrain(
                    lineID: line.lineID, destinationName: "",
                    departureDate: nil, waitMinutes: nil,
                    source: .headway, isArriving: false, isTomorrow: false,
                    headwayText: headway.map { "約每 \($0.min)–\($0.max) 分鐘一班" }
                        ?? "目前無班距資料"))
            }
        }
        return results
    }

    func firstLast(system: MetroSystem, stationID: String) async throws -> [FirstLastRow] {
        let entries = try await fetch([FirstLastEntry].self,
                                      path: "/metro/FirstLastTimetable/\(system.rawValue)",
                                      filter: "StationID eq '\(stationID)'",
                                      ttl: 6 * 60 * 60)
        return entries.compactMap { entry in
            guard entry.FirstTrainTime != nil || entry.LastTrainTime != nil else { return nil }
            return FirstLastRow(lineID: entry.LineID ?? "",
                                destinationName: entry.DestinationStationName?.text ?? "",
                                firstTime: entry.FirstTrainTime.map { String($0.prefix(5)) },
                                lastTime: entry.LastTrainTime.map { String($0.prefix(5)) })
        }
    }

    /// 捷運通告（即時不快取；正常營運那筆濾掉）
    func metroAlerts() async throws -> [MetroAlert] {
        var all: [MetroAlert] = []
        var hadSuccess = false
        for system in MetroSystem.allCases {
            do {
                let data = try await fetchData(path: "/metro/Alert/\(system.rawValue)", ttl: 10 * 60,
                                               maxRetries: 1, priority: .low, timeout: 10)
                let entries: [MetroAlertEntry]
                if let array = try? JSONDecoder().decode([MetroAlertEntry].self, from: data) {
                    entries = array
                } else if let wrapper = try? JSONDecoder().decode(MetroAlertWrapper.self, from: data) {
                    entries = wrapper.Alerts ?? []
                } else {
                    entries = []
                }
                hadSuccess = true
                all += entries
                    .filter { ($0.Status ?? 0) != 1 && !($0.Title ?? "").contains("正常營運") }
                    .map { MetroAlert(title: $0.Title ?? "營運通告",
                                      description: $0.Description ?? "") }
            } catch {
                continue
            }
        }
        if !hadSuccess { throw APIError.http(502) }
        return all
    }

    // MARK: 時刻表推導（比照捷運網站邏輯，含跨午夜營運日）

    private struct DirectionGroup {
        var lineID: String
        var destinationName: String
        var entries: [TimetableEntry]
    }

    private func groupTimetable(_ entries: [TimetableEntry]) -> [DirectionGroup] {
        var order: [String] = []
        var map: [String: DirectionGroup] = [:]
        for entry in entries {
            let destID = entry.DestinationStaionID ?? entry.DestinationStationID
                ?? entry.DestinationStationName?.text ?? "?"
            let key = "\(entry.LineID ?? "")|\(destID)"
            if map[key] == nil {
                order.append(key)
                map[key] = DirectionGroup(
                    lineID: entry.LineID ?? "",
                    destinationName: entry.DestinationStationName?.text ?? destID,
                    entries: [])
            }
            map[key]?.entries.append(entry)
        }
        return order.compactMap { map[$0] }
    }

    private var taipeiCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei") ?? .current
        return calendar
    }

    private func directionVisibleToday(_ entries: [TimetableEntry], now: Date) -> Bool {
        let calendar = taipeiCalendar
        let weekday = calendar.component(.weekday, from: now)
        if entries.contains(where: { $0.ServiceDay?.matches(weekday: weekday) ?? true }) {
            return true
        }
        if calendar.component(.hour, from: now) < 4,
           let yesterday = calendar.date(byAdding: .day, value: -1, to: now) {
            let yesterdayWeekday = calendar.component(.weekday, from: yesterday)
            return entries.contains {
                $0.ServiceDay?.matches(weekday: yesterdayWeekday) ?? true
            }
        }
        return false
    }

    private func parseMinutes(_ text: String?) -> Int? {
        guard let text else { return nil }
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2 else { return nil }
        let minutes = parts[0] * 60 + parts[1]
        return minutes <= 29 * 60 ? minutes : nil
    }

    private struct Departure {
        var date: Date
        var waitMinutes: Int
        var isTomorrow: Bool
    }

    private func upcomingDepartures(_ entries: [TimetableEntry], now: Date,
                                    limit: Int) -> [Departure] {
        let calendar = taipeiCalendar
        let startOfDay = calendar.startOfDay(for: now)
        let nowMinutes = Double(calendar.component(.hour, from: now) * 60
            + calendar.component(.minute, from: now))
            + Double(calendar.component(.second, from: now)) / 60
        var candidates: [Double] = []
        for offset in [-1, 0, 1] {
            guard let serviceDate = calendar.date(byAdding: .day, value: offset, to: now)
            else { continue }
            let weekday = calendar.component(.weekday, from: serviceDate)
            for entry in entries {
                guard entry.ServiceDay?.matches(weekday: weekday) ?? true else { continue }
                for trip in entry.Timetables ?? [] {
                    guard var minutes = parseMinutes(trip.DepartureTime ?? trip.ArrivalTime)
                    else { continue }
                    if minutes < 4 * 60 { minutes += 1440 }
                    let absolute = Double(offset * 1440 + minutes)
                    if absolute >= nowMinutes - 0.5 {
                        candidates.append(absolute)
                    }
                }
            }
        }
        var seen = Set<Int>()
        let unique = candidates.sorted().filter { seen.insert(Int($0)).inserted }
        return unique.prefix(max(1, limit)).map { absolute in
            Departure(date: startOfDay.addingTimeInterval(absolute * 60),
                      waitMinutes: max(0, Int((absolute - nowMinutes).rounded())),
                      isTomorrow: absolute >= 1440)
        }
    }

    private func currentHeadway(_ entries: [FrequencyEntry],
                                now: Date) -> (min: Int, max: Int)? {
        let calendar = taipeiCalendar
        let nowMinutes = calendar.component(.hour, from: now) * 60
            + calendar.component(.minute, from: now)
        let probe = nowMinutes < 4 * 60 ? nowMinutes + 1440 : nowMinutes
        let serviceDate = nowMinutes < 4 * 60
            ? (calendar.date(byAdding: .day, value: -1, to: now) ?? now) : now
        let weekday = calendar.component(.weekday, from: serviceDate)
        for entry in entries {
            guard entry.ServiceDay?.matches(weekday: weekday) ?? true else { continue }
            for headway in entry.Headways ?? [] {
                guard var start = parseMinutes(headway.StartTime),
                      var end = parseMinutes(headway.EndTime),
                      let minHeadway = headway.MinHeadwayMins, minHeadway > 0
                else { continue }
                if start < 4 * 60 { start += 1440 }
                if end <= start { end += 1440 }
                if probe >= start && probe < end {
                    return (minHeadway, max(headway.MaxHeadwayMins ?? minHeadway, minHeadway))
                }
            }
        }
        return nil
    }

    // MARK: YouBike 全量站名清單（只在搜尋站名時抓，磁碟快取 12 小時）

    func bikeStations(city: City, forceRefresh: Bool = false) async throws -> StationListResult<BikeStation> {
        let defaults = UserDefaults.standard
        let cacheKey = "cache.bikeStations.\(city.rawValue)"
        let cached: [BikeStation]? = defaults.data(forKey: cacheKey)
            .flatMap { try? JSONDecoder().decode([BikeStation].self, from: $0) }
        let cachedAt = defaults.object(forKey: cacheKey + "At") as? Date
        if !forceRefresh, let cached, !cached.isEmpty, let cachedAt,
           Date().timeIntervalSince(cachedAt) < Self.stationListTTL {
            return StationListResult(items: cached, isStale: false)
        }
        do {
            let entries = try await fetch([BikeStationEntry].self,
                                          path: "/bike/Station/City/\(city.rawValue)",
                                          select: Self.bikeStationSelect,
                                          ttl: 6 * 60 * 60)
            let stations = entries.compactMap { entry -> BikeStation? in
                guard let uid = entry.StationUID,
                      let rawName = entry.StationName?.text, !rawName.isEmpty
                else { return nil }
                return BikeStation(
                    cityRaw: city.rawValue, stationUID: uid,
                    stationID: entry.StationID ?? uid,
                    name: Self.cleanBikeName(rawName),
                    address: entry.StationAddress?.text,
                    capacity: entry.BikesCapacity,
                    latitude: entry.StationPosition?.PositionLat,
                    longitude: entry.StationPosition?.PositionLon)
            }
            if !stations.isEmpty, let data = try? JSONEncoder().encode(stations) {
                defaults.set(data, forKey: cacheKey)
                defaults.set(Date(), forKey: cacheKey + "At")
            }
            return StationListResult(items: stations, isStale: false)
        } catch {
            if let cached, !cached.isEmpty {
                return StationListResult(items: cached, isStale: true)
            }
            throw error
        }
    }

    static func cleanBikeName(_ raw: String) -> String {
        var name = raw
        for prefix in ["YouBike2.0_", "YouBike1.0_", "YouBike_"] {
            if name.hasPrefix(prefix) {
                name = String(name.dropFirst(prefix.count))
                break
            }
        }
        return name
    }

    /// 本機搜尋 YouBike（站名／地址），不逐字打 API
    static func searchBike(_ stations: [BikeStation], keyword: String) -> [BikeStation] {
        let query = keyword.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        let normalizedQuery = query.replacingOccurrences(of: "臺", with: "台")
        return stations.filter {
            $0.name.replacingOccurrences(of: "臺", with: "台").contains(normalizedQuery)
                || ($0.address ?? "").replacingOccurrences(of: "臺", with: "台")
                    .contains(normalizedQuery)
        }
    }

    // MARK: YouBike 車數（45 秒快取 + 加強重試）

    private struct AvailabilityCacheEntry {
        var value: BikeAvailability
        var fetchedAt: Date
    }
    private static var availabilityCache: [String: AvailabilityCacheEntry] = [:]
    private static let availabilityCacheTTL: TimeInterval = 60

    /// 即時車數：45 秒內同站不重複打 API。
    /// 批次每批最多 8 站循序查（線上 Worker 的 or-filter 上限實測低於 24，
    /// 24 站回 400、10 站以內正常；取 8 站留安全邊際），經 RequestGate 節流。
    /// 查到一批就用 onPartial 回報累計結果（最近站先傳入就先顯示）；
    /// 單批失敗不影響其他批。重試最多 3 次（退避約 1/2/4 秒+抖動）。
    /// 重抓失敗時若有上一份快取就退回上一份（畫面有資料時間可辨識），完全沒資料才丟錯。
    func bikeAvailability(city: City, uids: [String],
                          onPartial: (@MainActor @Sendable ([String: BikeAvailability]) -> Void)? = nil)
        async throws -> [String: BikeAvailability] {
        var seen = Set<String>()
        let unique = uids.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !unique.isEmpty else { return [:] }

        var result: [String: BikeAvailability] = [:]
        var stale: [String: BikeAvailability] = [:]
        var toFetch: [String] = []
        Self.cacheLock.lock()
        for uid in unique {
            if let entry = Self.availabilityCache["\(city.rawValue)|\(uid)"] {
                if Date().timeIntervalSince(entry.fetchedAt) < Self.availabilityCacheTTL {
                    result[uid] = entry.value
                } else {
                    stale[uid] = entry.value
                    toFetch.append(uid)
                }
            } else {
                toFetch.append(uid)
            }
        }
        Self.cacheLock.unlock()
        if !result.isEmpty {
            await onPartial?(result)
        }
        if toFetch.isEmpty { return result }

        var lastError: Error?
        var index = 0
        while index < toFetch.count {
            let chunk = Array(toFetch[index..<min(index + 8, toFetch.count)])
            index += chunk.count
            let filter = chunk.map { "StationUID eq '\($0)'" }
                .joined(separator: " or ")
            do {
                let entries = try await fetch(
                    [BikeAvailabilityEntry].self,
                    path: "/bike/Availability/City/\(city.rawValue)",
                    filter: filter, select: Self.bikeAvailabilitySelect,
                    ttl: nil, maxRetries: 1)
                let now = Date()
                Self.cacheLock.lock()
                for entry in entries {
                    guard let uid = entry.StationUID else { continue }
                    let value = BikeAvailability(
                        stationUID: uid, serviceStatus: entry.ServiceStatus,
                        rentBikes: entry.AvailableRentBikes,
                        returnBikes: entry.AvailableReturnBikes,
                        generalBikes: entry.AvailableRentBikesDetail?.GeneralBikes,
                        electricBikes: entry.AvailableRentBikesDetail?.ElectricBikes,
                        updateTime: entry.SrcUpdateTime)
                    result[uid] = value
                    Self.availabilityCache["\(city.rawValue)|\(uid)"] =
                        AvailabilityCacheEntry(value: value, fetchedAt: now)
                }
                Self.cacheLock.unlock()
                // 查到一批先顯示一批，不等全部批次完成
                await onPartial?(result)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 單批失敗不影響其他批，繼續查下一批
                lastError = error
                continue
            }
        }
        // 部分成功：新鮮快取 + 上一份舊快取先撐著；一站都沒有才丟錯給畫面
        for (uid, value) in stale where result[uid] == nil {
            result[uid] = value
        }
        if result.isEmpty, let lastError { throw lastError }
        return result
    }

    // MARK: 附近 YouBike（spatial 小查詢，不下載全量清單）

    /// 附近站點 + 車數。站點用 Station spatialFilter nearby（雙市都查、payload 小），
    /// 半徑至少 1000 公尺；車數依距離由近到遠每 8 站一批循序查。
    /// onPartial 逐步回報：站點先到先顯示、車數查到一批更新一批。
    /// 任一環節失敗都盡量部分成功：單市失敗不擋另一市、
    /// 車數失敗照樣回站點（availability 為 nil）。
    func nearbyBikes(latitude: Double, longitude: Double,
                     radiusMeters: Int, limit: Int,
                     onPartial: (@MainActor @Sendable (NearbyBikeLoad) -> Void)? = nil)
        async -> NearbyBikeLoad {
        let radius = max(radiusMeters, 1000)
        let spatial = String(format: "nearby(%.5f,%.5f,%d)", latitude, longitude, radius)
        let origin = CLLocation(latitude: latitude, longitude: longitude)

        var found: [(station: BikeStation, distance: Double)] = []
        var successCities = 0
        var failedCities = 0
        for city in City.allCases {
            do {
                let entries = try await fetch(
                    [BikeStationEntry].self,
                    path: "/bike/Station/City/\(city.rawValue)",
                    spatial: spatial, select: Self.bikeStationSelect,
                    ttl: 10 * 60)
                successCities += 1
                for entry in entries {
                    guard let uid = entry.StationUID,
                          let rawName = entry.StationName?.text, !rawName.isEmpty
                    else { continue }
                    let station = BikeStation(
                        cityRaw: city.rawValue, stationUID: uid,
                        stationID: entry.StationID ?? uid,
                        name: Self.cleanBikeName(rawName),
                        address: entry.StationAddress?.text,
                        capacity: entry.BikesCapacity,
                        latitude: entry.StationPosition?.PositionLat,
                        longitude: entry.StationPosition?.PositionLon)
                    let distance: Double
                    if let coordinate = station.coordinate {
                        distance = origin.distance(
                            from: CLLocation(latitude: coordinate.latitude,
                                             longitude: coordinate.longitude))
                    } else {
                        distance = Double(radius)
                    }
                    found.append((station: station, distance: distance))
                }
            } catch {
                failedCities += 1
                continue
            }
        }

        var load = NearbyBikeLoad()
        load.partialStationFailure = failedCities > 0 && successCities > 0
        load.stationFetchFailed = successCities == 0
        if load.stationFetchFailed { return load }

        // 同站去重（雙市邊界可能重複），依距離排序取最近 limit 站
        var seen = Set<String>()
        let nearest = found
            .sorted { $0.distance < $1.distance }
            .filter { seen.insert($0.station.id).inserted }
            .prefix(limit)

        // 站點先顯示（車數 --），車數再逐批補上
        load.items = nearest.map { item in
            NearbyBikeItem(station: item.station, distance: item.distance,
                           availability: nil)
        }
        if !load.items.isEmpty {
            await onPartial?(load)
        }

        // 依距離由近到遠每 8 站一批（跨市分開打），最近站車數最先出現；
        // 單批失敗不影響其他批
        var availabilityByID: [String: BikeAvailability] = [:]
        var anyBatchFailed = false
        let ordered = Array(nearest)
        var index = 0
        while index < ordered.count {
            let chunk = Array(ordered[index..<min(index + 8, ordered.count)])
            index += chunk.count
            for city in City.allCases {
                let uids = chunk.filter { $0.station.cityRaw == city.rawValue }
                    .map { $0.station.stationUID }
                guard !uids.isEmpty else { continue }
                do {
                    let result = try await bikeAvailability(city: city, uids: uids)
                    for (uid, value) in result {
                        availabilityByID["\(city.rawValue)|\(uid)"] = value
                    }
                } catch {
                    anyBatchFailed = true
                }
            }
            load.items = ordered.map { item in
                NearbyBikeItem(station: item.station, distance: item.distance,
                               availability: availabilityByID[item.station.id])
            }
            await onPartial?(load)
        }
        load.availabilityFailed = anyBatchFailed
        return load
    }

    /// 依距離排序的附近清單（本機清單計算，不打 spatial API，穩定不撞限流）
    static func nearby<T>(_ items: [T], latitude: Double, longitude: Double,
                          radiusMeters: Int, limit: Int,
                          coordinate: (T) -> CLLocationCoordinate2D?)
        -> [(item: T, distance: Double)] {
        let origin = CLLocation(latitude: latitude, longitude: longitude)
        return items.compactMap { item -> (T, Double)? in
            guard let coord = coordinate(item) else { return nil }
            let distance = origin.distance(
                from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
            return distance <= Double(radiusMeters) ? (item, distance) : nil
        }
        .sorted { $0.1 < $1.1 }
        .prefix(limit)
        .map { (item: $0.0, distance: $0.1) }
    }
}

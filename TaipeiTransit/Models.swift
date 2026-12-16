import Foundation
import CoreLocation

enum City: String, Codable, CaseIterable {
    case taipei = "Taipei"
    case newTaipei = "NewTaipei"

    var displayName: String {
        switch self {
        case .taipei: return "臺北市"
        case .newTaipei: return "新北市"
        }
    }
}

/// 搜尋結果 / 收藏 / 最近查詢共用的路線摘要
struct RouteSummary: Identifiable, Hashable, Codable {
    var routeName: String
    var cityRaw: String
    var departure: String
    var destination: String

    var city: City { City(rawValue: cityRaw) ?? .taipei }
    var id: String { "\(cityRaw)|\(routeName)" }
}

struct RouteDestination: Hashable {
    var summary: RouteSummary
    var initialDirection: Int? = nil
    /// 從動態島點入時要選取並捲動到的站牌
    var focusStopUID: String? = nil
    var focusStopID: String? = nil
    var focusStopName: String? = nil
}

/// 通勤卡片釘選（路線 + 方向 + 站牌）
struct CommutePin: Identifiable, Hashable, Codable {
    var routeName: String
    var cityRaw: String
    var direction: Int
    var destination: String
    var stopUID: String?
    var stopID: String?
    var stopName: String

    var city: City { City(rawValue: cityRaw) ?? .taipei }
    var id: String { "\(cityRaw)|\(routeName)|\(direction)|\(stopUID ?? stopID ?? stopName)" }
}

// MARK: - TDX 回傳模型（經 Worker proxy，欄位名與 TDX 原始 JSON 一致）

struct LocalizedName: Decodable, Hashable {
    var Zh_tw: String?
    var En: String?
    var text: String { Zh_tw ?? En ?? "" }
}

struct BusPosition: Decodable, Hashable {
    var PositionLon: Double?
    var PositionLat: Double?
    var coordinate: CLLocationCoordinate2D? {
        guard let lon = PositionLon, let lat = PositionLat else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

struct BusStop: Decodable, Identifiable, Hashable {
    var StopUID: String?
    var StopID: String?
    var StopName: LocalizedName?
    var StopPosition: BusPosition?
    var StopSequence: Int?

    var id: String { StopUID ?? StopID ?? "\(StopSequence ?? 0)-\(StopName?.text ?? "")" }
    var name: String { StopName?.text ?? "" }
    var sequence: Int { StopSequence ?? 0 }
    var coordinate: CLLocationCoordinate2D? { StopPosition?.coordinate }
}

/// 路線搜尋共用：分類快捷鍵、跳蛙內建名單、關鍵字正規化（與網站一致）。
/// 跳蛙公車 TDX 正式名稱多數沒有「跳蛙」字（如「蘆洲-南港」），
/// contains 只查得到 853跳蛙/939跳蛙，故內建名單（全部新北）合併顯示。
enum RouteSearch {
    static let categories = ["紅", "藍", "綠", "棕", "橘", "小", "幹線", "先導",
                             "市民", "跳蛙", "內科", "南軟", "夜間", "貓空",
                             "懷恩", "F", "R", "T"]

    static let jumpFrogRouteNames = [
        "瑞芳-松山車站(北客)",
        "瑞芳-內科(北客)",
        "中和自立路-新店",
        "捷運七張站-全球工業區",
        "新店北新路-政大一街",
        "三重-內科",
        "蘆洲-中正高中",
        "土城-南天母廣場",
        "五股-內湖科技園區",
        "中和左岸社區-捷運頂溪站",
        "中和環河西路-永和仁愛路",
        "捷運頂溪站-捷運頂埔站",
        "土城金城路-樹林大安路",
        "萬里-內湖科技園區",
        "林口(文化三路)-捷運圓山站",
        "捷運蘆洲站-內湖科技園區",
        "林口-捷運圓山站",
        "林口-內湖科技園區",
        "林口-臺北長庚醫院",
        "林口-臺北車站(承德)",
        "林口(文化北路)-捷運圓山站",
        "林口-板橋",
        "林口-捷運府中站",
        "新店-汐止",
        "汐止-台北101",
        "瑞芳-松山車站(基客)",
        "瑞芳-內科(基客)",
        "瑞芳-南港",
        "蘆洲中正路-士林中正路",
        "淡水-內湖科技園區",
        "淡水-國道1號-南港車站",
        "淡水新市鎮-板橋",
        "新店(綠中海)-捷運新店站",
        "蘆洲-南港",
        "蘆洲-內湖",
        "三峽-捷運台大醫院站",
        "鶯歌火車站-中正紀念堂",
        "捷運景安站-三峽臺北大學",
        "泰山-內湖",
        "泰山-內湖(直達)",
        "853跳蛙",
        "石門-捷運紅樹林站",
        "939跳蛙",
        "鶯歌火車站-松山機場",
        "新店高中-三峽",
        "三峽-內科",
        "三峽-捷運府中站",
        "三峽-臺北市信義區",
        "捷運忠孝復興站-三峽",
        "中和-新北板橋公車站",
        "林口-捷運忠孝敦化站",
        "樹林後火車站-海洋公園",
        "湯泉-大坪林-湯泉",
        "台北小城-大坪林",
        "湯泉-崇光中學",
        "湯泉-十四張-大坪林"
    ]

    /// 關鍵字正規化：全形連字號/括號轉半形、去掉空白、去掉尾綴「跳蛙公車/公車」
    /// （例：石門-捷運紅樹林站 跳蛙公車 → 石門-捷運紅樹林站；跳蛙公車 → 跳蛙）
    static func normalize(_ input: String) -> String {
        var value = input.trimmingCharacters(in: .whitespaces)
        for dash in ["－", "—", "–", "―"] {
            value = value.replacingOccurrences(of: dash, with: "-")
        }
        value = value.replacingOccurrences(of: "（", with: "(")
                     .replacingOccurrences(of: "）", with: ")")
                     .replacingOccurrences(of: " ", with: "")
                     .replacingOccurrences(of: "\u{3000}", with: "")
        if value.hasSuffix("跳蛙公車") {
            value = String(value.dropLast(4))
            if value.isEmpty { value = "跳蛙" }
        } else if value.count > 2 && value.hasSuffix("公車") {
            value = String(value.dropLast(2))
        }
        return value
    }

    /// 由路線名拆起訖（跳蛙內建名單顯示用，近似即可）
    static func terminals(for name: String) -> (departure: String, destination: String) {
        switch name {
        case "853跳蛙": return ("三芝", "捷運紅樹林站")
        case "939跳蛙": return ("三峽", "臺北市政府")
        default:
            let parts = name.split(separator: "-").map(String.init)
            guard parts.count >= 2, let first = parts.first, let last = parts.last else {
                return ("", "")
            }
            return (first, last)
        }
    }

    static var jumpFrogSummaries: [RouteSummary] {
        jumpFrogRouteNames.map { name in
            let ends = terminals(for: name)
            return RouteSummary(routeName: name,
                                cityRaw: City.newTaipei.rawValue,
                                departure: ends.departure,
                                destination: ends.destination)
        }
    }
}

/// TDX Route 端點回傳（路線搜尋用，經 Worker $select 只取輕量欄位）
struct RouteEntry: Decodable {
    var RouteUID: String?
    var RouteName: LocalizedName?
    var DepartureStopNameZh: String?
    var DestinationStopNameZh: String?
}

struct StopsOfRoute: Decodable {
    var RouteUID: String?
    var RouteID: String?
    var RouteName: LocalizedName?
    var Direction: Int?
    var Stops: [BusStop]?
}

struct ETAEntry: Decodable {
    var RouteName: LocalizedName?
    var DestinationStopName: LocalizedName?
    var StopUID: String?
    var StopID: String?
    var StopName: LocalizedName?
    var Direction: Int?
    var EstimateTime: Int?
    var StopStatus: Int?
    var NextBusTime: String?
    var PlateNumb: String?
    /// 前端標記的資料來源城市（TDX 回傳無此欄位；跨市合併看板用）
    var sourceCityRaw: String?

    /// 預估到站時間（Live Activity 倒數用）；無即時預估回 nil
    var arrivalDate: Date? {
        guard (StopStatus ?? 0) == 0, let seconds = EstimateTime else { return nil }
        return Date().addingTimeInterval(TimeInterval(max(0, seconds)))
    }

    var displayText: String { displayText(mode: .minutes) }

    /// 與網站一致的狀態文字對應；mode 由設定「ETA 顯示方式」決定
    /// elapsedSeconds：資料抓回來後經過的秒數，顯示時本地遞減推估，
    /// 刷新間隔拉長到 30-60 秒也不用打 API 就能讓分鐘數往下走。
    func displayText(mode: ETADisplayMode, elapsedSeconds: Double = 0) -> String {
        switch StopStatus ?? 0 {
        case 0:
            guard let raw = EstimateTime else { return "—" }
            let seconds = max(0, raw - Int(elapsedSeconds))
            if seconds < 60 { return "進站中" }
            if mode == .clock {
                let arrival = Date().addingTimeInterval(TimeInterval(seconds))
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "zh_TW")
                formatter.dateFormat = "HH:mm"
                return "\(formatter.string(from: arrival)) 到站"
            }
            return "約 \(max(1, Int((Double(seconds) / 60.0).rounded()))) 分"
        case 1:
            if let next = NextBusTime, let hhmm = Self.hhmm(from: next) {
                return "尚未發車 \(hhmm)"
            }
            return "尚未發車"
        case 2: return "交管不停靠"
        case 3: return "末班車已過"
        case 4: return "今日未營運"
        default: return "—"
        }
    }

    var isArrivingSoon: Bool { isArrivingSoon(elapsedSeconds: 0) }

    func isArrivingSoon(elapsedSeconds: Double) -> Bool {
        (StopStatus ?? 0) == 0
            && (EstimateTime ?? Int.max) - Int(elapsedSeconds) < 180
    }

    static func hhmm(from iso: String) -> String? {
        // TDX 時間格式例：2026-12-12T06:00:00+08:00
        let parts = iso.split(separator: "T")
        guard parts.count == 2 else { return nil }
        return String(parts[1].prefix(5))
    }
}

struct VehiclePosition: Decodable, Identifiable {
    var PlateNumb: String?
    var Direction: Int?
    var BusPosition: BusPosition?
    var Speed: Double?
    var Azimuth: Double?
    var GPSTime: String?

    var id: String { PlateNumb ?? UUID().uuidString }
    var plate: String { PlateNumb ?? "—" }
    var coordinate: CLLocationCoordinate2D? { BusPosition?.coordinate }
}

struct ShapeEntry: Decodable {
    var Direction: Int?
    var Geometry: String?

    /// 解析 WKT：LINESTRING (lon lat, ...) 或 MULTILINESTRING ((...), (...))
    var coordinates: [CLLocationCoordinate2D] {
        guard let geometry = Geometry else { return [] }
        var result: [CLLocationCoordinate2D] = []
        let scanner = Scanner(string: geometry)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: "LINESTRINGMULTI(), ")
        while !scanner.isAtEnd {
            if let lon = scanner.scanDouble(), let lat = scanner.scanDouble() {
                result.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            } else {
                break
            }
        }
        return result
    }
}

struct VehicleInfo: Decodable {
    var PlateNumb: String?
    var IsLowFloor: Bool?
    var IsElectric: Bool?
}

/// Alert 的 Scope 結構在不同縣市可能略有差異，用遞迴 JSON 值寬容解析，
/// 再判斷 Scope 內是否出現本路線名稱 / RouteID。
enum JSONValue: Decodable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            self = .null
        }
    }

    func containsString(_ target: String) -> Bool {
        switch self {
        case .string(let value): return value == target
        case .array(let values): return values.contains { $0.containsString(target) }
        case .object(let dict): return dict.values.contains { $0.containsString(target) }
        default: return false
        }
    }
}

struct AlertEntry: Decodable, Identifiable {
    var AlertID: String?
    var Title: String?
    var Description: String?
    var Scope: JSONValue?
    var PublishTime: String?
    var StartTime: String?
    var EndTime: String?

    /// 依 Start/End 判斷是否生效中；時間欄位缺失或解析不了就視為生效（寬容）
    var isActiveNow: Bool {
        let now = Date()
        if let start = Self.parseDate(StartTime), start > now { return false }
        if let end = Self.parseDate(EndTime), end < now { return false }
        return true
    }

    private static func parseDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: text)
    }

    var id: String { AlertID ?? (Title ?? UUID().uuidString) }

    func applies(toRoute routeName: String, routeID: String?) -> Bool {
        guard let scope = Scope else { return false }
        if scope.containsString(routeName) { return true }
        if let routeID, scope.containsString(routeID) { return true }
        return false
    }
}

struct ScheduleEntry: Decodable {
    struct StopTime: Decodable {
        var StopSequence: Int?
        var ArrivalTime: String?
        var DepartureTime: String?
    }
    struct Timetable: Decodable {
        var TripID: String?
        var StopTimes: [StopTime]?
    }
    var RouteID: String?
    var Direction: Int?
    var Timetables: [Timetable]?

    /// 由班表推導末班車發車時間（首站 DepartureTime 最大值，HH:mm）
    var lastDepartureHHmm: String? {
        var candidates: [String] = []
        for timetable in Timetables ?? [] {
            let stopTimes = timetable.StopTimes ?? []
            let first = stopTimes.min { ($0.StopSequence ?? 0) < ($1.StopSequence ?? 0) }
            if let time = first?.DepartureTime ?? first?.ArrivalTime {
                candidates.append(String(time.prefix(5)))
            }
        }
        return candidates.max()
    }
}


/// 名稱欄位寬容解碼：TDX 有些資源是 {Zh_tw, En} 物件、有些是純字串
struct FlexibleName: Decodable, Hashable {
    var text: String
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            text = value
        } else if let localized = try? container.decode(LocalizedName.self) {
            text = localized.text
        } else {
            text = ""
        }
    }
}

/// TDX Station（站位）：一個站位含多個站牌（不同路線/方向）
struct StationStop: Decodable, Hashable {
    /// 前端標記的資料來源城市（TDX 回傳無此欄位；跨市合併用）
    var sourceCityRaw: String?
    var StopUID: String?
    var StopID: String?
    var StopName: FlexibleName?
    var RouteUID: String?
    var RouteID: String?
    var RouteName: FlexibleName?
}

struct StationEntry: Decodable {
    var StationID: String?
    var StationName: FlexibleName?
    var StationPosition: BusPosition?
    var StationAddress: String?
    var Stops: [StationStop]?
}

/// 首頁附近站牌（Station + 縣市 + 距離）
struct NearbyStation: Identifiable, Hashable {
    var stationID: String
    var name: String
    var cityRaw: String
    /// 跨市合併後涵蓋的城市（同 StationID 在臺北＋新北都有資料時為兩者）
    var cityRaws: [String] = []
    var distance: Double
    var stops: [StationStop]
    /// 站牌地址（StationAddress 原文，可能含「(向東)」之類方位括號）
    var address: String? = nil
    /// 方向標示「往<終點>」，由經過路線站序非同步推導後填入；推導前/失敗為 nil
    var directionLabel: String? = nil

    /// 去掉方位括號後的地址本體（不顯示往東往西）；無地址或清完為空回 nil
    var cleanAddress: String? {
        guard let address else { return nil }
        var result = ""
        var depth = 0
        var segment = ""
        for character in address {
            if character == "(" || character == "（" {
                if depth == 0 { segment = "" }
                depth += 1
                continue
            }
            if character == ")" || character == "）" {
                if depth > 0 {
                    depth -= 1
                    if depth == 0 {
                        // 括號內容是方位說明就整段丟掉，其他括號內容保留
                        let isDirectionNote = segment.contains("向")
                            || ["東行", "西行", "南行", "北行"].contains(segment)
                        if !isDirectionNote {
                            result += "(\(segment))"
                        }
                    }
                    continue
                }
            }
            if depth > 0 {
                segment.append(character)
            } else {
                result.append(character)
            }
        }
        let trimmed = result.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 顯示用方向標示：優先「往<終點>」，推導不到退回地址，都沒有就不顯示
    var directionText: String? {
        directionLabel ?? cleanAddress
    }

    var city: City { City(rawValue: cityRaw) ?? .taipei }
    /// 同一實體站牌跨市只出現一列：以 StationID 為唯一鍵
    var id: String { stationID }
    var isCrossCity: Bool { Set(cityRaws).count > 1 }
    var cityLabel: String { isCrossCity ? "雙北" : city.displayName }

    /// 某路線的資料來源城市（點看板班次時用對的城市載入路線）
    func cityRaw(forRoute routeName: String) -> String {
        stops.first { $0.RouteName?.text == routeName }?.sourceCityRaw ?? cityRaw
    }

    /// 經過路線（去重、排序）
    var routeNames: [String] {
        Array(Set(stops.compactMap { $0.RouteName?.text }.filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var distanceText: String {
        distance < 1000 ? "\(Int(distance.rounded())) 公尺"
                        : String(format: "%.1f 公里", distance / 1000)
    }
}

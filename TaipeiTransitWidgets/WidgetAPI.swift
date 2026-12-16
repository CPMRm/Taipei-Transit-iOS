import Foundation

/// 小工具自己的 API 抓取：每次 timeline 更新直接打既有兩個 Worker，
/// 不依賴主 App 背景執行、不需要 App Group 共享資料（簽名風險最低）。
/// 抓不到回 nil，畫面顯示清楚的佔位狀態，不放假資料。
enum WidgetAPI {
    private static let busBase = "https://transit-bus-api-tw.rmcpmstore.workers.dev/api/bus"
    private static let metroBase = "https://metro-bike-api-tw.rmcpmstore.workers.dev/api"

    struct BusInfo {
        var routeName: String
        var stopName: String
        var destination: String
        var minutesText: String
        var topStops: [(stopName: String, minutesText: String)]
    }

    struct MetroInfo {
        var stationName: String
        var lineID: String
        var directions: [(destination: String, timeText: String, isArriving: Bool)]
    }

    struct BikeInfo {
        var stations: [(name: String, rent: Int, returnCount: Int, electric: Int)]
    }

    private struct WName: Decodable {
        var Zh_tw: String?
        var text: String { Zh_tw ?? "" }
    }

    private static func fetch<T: Decodable>(_ type: [T].Type, urlString: String) async throws -> [T] {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("widget/1.0", forHTTPHeaderField: "X-TaipeiTransit-Client")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([T].self, from: data)
    }

    private static func encodedFilter(_ filter: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return filter.addingPercentEncoding(withAllowedCharacters: allowed) ?? filter
    }

    /// 台／臺容錯（YouBike 站名用「臺北車站」、捷運站名用「台北車站」）
    private static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "臺", with: "台")
    }

    // MARK: 公車 ETA

    private struct BusETAEntry: Decodable {
        var StopName: WName?
        var DestinationStopName: WName?
        var EstimateTime: Int?
        var StopStatus: Int?
    }

    static func bus(routeName: String, stopName: String, cityRaw: String) async -> BusInfo? {
        let route = routeName.trimmingCharacters(in: .whitespaces)
        guard !route.isEmpty else { return nil }
        let filter = encodedFilter("RouteName/Zh_tw eq '\(route.replacingOccurrences(of: "'", with: ""))'")
        let url = "\(busBase)/EstimatedTimeOfArrival/City/\(cityRaw)?$format=JSON&$filter=\(filter)"
        guard let entries = try? await fetch([BusETAEntry].self, urlString: url) else {
            return nil
        }
        let live = entries.filter { ($0.StopStatus ?? 0) == 0 && $0.EstimateTime != nil }
            .sorted { ($0.EstimateTime ?? Int.max) < ($1.EstimateTime ?? Int.max) }
        guard !live.isEmpty else { return nil }

        func minutesText(_ entry: BusETAEntry) -> String {
            let seconds = entry.EstimateTime ?? 0
            if seconds < 60 { return "進站中" }
            return "約 \(max(1, Int((Double(seconds) / 60).rounded()))) 分"
        }

        let wantedStop = stopName.trimmingCharacters(in: .whitespaces)
        let picked = wantedStop.isEmpty
            ? live[0]
            : (live.first { ($0.StopName?.text ?? "").contains(wantedStop) } ?? live[0])

        var seenStops = Set<String>()
        var topStops: [(stopName: String, minutesText: String)] = []
        for entry in live {
            let name = entry.StopName?.text ?? ""
            guard !name.isEmpty, seenStops.insert(name).inserted else { continue }
            topStops.append((stopName: name, minutesText: minutesText(entry)))
            if topStops.count >= 3 { break }
        }
        return BusInfo(routeName: route,
                       stopName: picked.StopName?.text ?? "",
                       destination: picked.DestinationStopName?.text ?? "",
                       minutesText: minutesText(picked),
                       topStops: topStops)
    }

    // MARK: 捷運下一班（站名搜尋 → 時刻表推導；TRTC 進站中優先）

    private struct MetroStationEntry: Decodable {
        var StationID: String?
        var StationName: WName?
    }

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
            let flags = [Sunday, Monday, Tuesday, Wednesday, Thursday, Friday, Saturday]
            if weekday >= 1 && weekday <= 7, let flag = flags[weekday - 1]?.value {
                return flag
            }
            let tag = ServiceTag ?? ""
            if tag.contains("假日") { return weekday == 1 || weekday == 7 }
            if tag.contains("平日") { return weekday >= 2 && weekday <= 6 }
            return true
        }
    }

    private struct TimetableEntry: Decodable {
        struct Trip: Decodable {
            var DepartureTime: String?
            var ArrivalTime: String?
        }
        var LineID: String?
        var DestinationStaionID: String?
        var DestinationStationID: String?
        var DestinationStationName: WName?
        var ServiceDay: ServiceDayEntry?
        var Timetables: [Trip]?
    }

    private struct LiveBoardEntry: Decodable {
        var DestinationStationName: WName?
        var TripHeadSign: String?
        var EstimateTime: Int?
    }

    static func metro(stationName: String, systemRaw: String) async -> MetroInfo? {
        var query = stationName.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return nil }
        if query.hasSuffix("站"), query.count > 1 {
            query = String(query.dropLast())
        }
        // 線上 Worker 白名單不允許 contains filter（實測 400），
        // 改抓全量站名清單（約 57KB）本機比對，台／臺容錯
        let stationURL = "\(metroBase)/metro/Station/\(systemRaw)?$format=JSON"
        guard let stations = try? await fetch([MetroStationEntry].self, urlString: stationURL),
              let station = stations.first(where: {
                  normalized($0.StationName?.text ?? "") == normalized(query)
              }) ?? stations.first(where: {
                  normalized($0.StationName?.text ?? "").contains(normalized(query))
              }),
              let stationID = station.StationID else {
            return nil
        }
        let name = station.StationName?.text ?? query

        let timetableFilter = encodedFilter("StationID eq '\(stationID)'")
        let timetableURL = "\(metroBase)/metro/StationTimeTable/\(systemRaw)?$format=JSON&$filter=\(timetableFilter)"
        let timetable = (try? await fetch([TimetableEntry].self, urlString: timetableURL)) ?? []

        var liveBoard: [LiveBoardEntry] = []
        if systemRaw == "TRTC" {
            let boardURL = "\(metroBase)/metro/LiveBoard/TRTC?$format=JSON&$filter=\(timetableFilter)"
            liveBoard = (try? await fetch([LiveBoardEntry].self, urlString: boardURL)) ?? []
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei") ?? .current
        let now = Date()
        let nowMinutes = Double(calendar.component(.hour, from: now) * 60
            + calendar.component(.minute, from: now))
            + Double(calendar.component(.second, from: now)) / 60

        // 依方向分組，每方向取最早一班
        var order: [String] = []
        var groups: [String: (lineID: String, destination: String, entries: [TimetableEntry])] = [:]
        for entry in timetable {
            let destID = entry.DestinationStaionID ?? entry.DestinationStationID
                ?? entry.DestinationStationName?.text ?? "?"
            let key = "\(entry.LineID ?? "")|\(destID)"
            if groups[key] == nil {
                order.append(key)
                groups[key] = (lineID: entry.LineID ?? "",
                               destination: entry.DestinationStationName?.text ?? destID,
                               entries: [])
            }
            groups[key]?.entries.append(entry)
        }

        var directions: [(destination: String, timeText: String, isArriving: Bool)] = []
        var lineID = ""
        for key in order {
            guard let group = groups[key] else { continue }
            if lineID.isEmpty { lineID = group.lineID }
            let arriving = liveBoard.first {
                ($0.EstimateTime ?? -1) == 0
                    && (($0.DestinationStationName?.text ?? "").contains(group.destination)
                        || ($0.TripHeadSign ?? "").contains(group.destination))
            }
            if arriving != nil {
                directions.append((destination: group.destination,
                                   timeText: "進站中", isArriving: true))
                continue
            }
            var best: Double?
            for offset in [-1, 0, 1] {
                guard let serviceDate = calendar.date(byAdding: .day, value: offset, to: now)
                else { continue }
                let weekday = calendar.component(.weekday, from: serviceDate)
                for entry in group.entries {
                    guard entry.ServiceDay?.matches(weekday: weekday) ?? true else { continue }
                    for trip in entry.Timetables ?? [] {
                        guard var minutes = parseMinutes(trip.DepartureTime ?? trip.ArrivalTime)
                        else { continue }
                        if minutes < 4 * 60 { minutes += 1440 }
                        let absolute = Double(offset * 1440 + minutes)
                        if absolute >= nowMinutes - 0.5,
                           best == nil || absolute < (best ?? .infinity) {
                            best = absolute
                        }
                    }
                }
            }
            if let best {
                let wait = max(0, Int((best - nowMinutes).rounded()))
                let clock = String(format: "%02d:%02d",
                                   Int(best) % 1440 / 60, Int(best) % 60)
                directions.append((destination: group.destination,
                                   timeText: "\(clock) · 約 \(wait) 分",
                                   isArriving: false))
            }
        }
        guard !directions.isEmpty else { return nil }
        return MetroInfo(stationName: name, lineID: lineID,
                         directions: Array(directions.prefix(4)))
    }

    private static func parseMinutes(_ text: String?) -> Int? {
        guard let text else { return nil }
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2 else { return nil }
        let minutes = parts[0] * 60 + parts[1]
        return minutes <= 29 * 60 ? minutes : nil
    }

    // MARK: YouBike 車數（站名關鍵字搜尋 → 即時車數）

    private struct BikeStationEntry: Decodable {
        var StationUID: String?
        var StationName: WName?
    }

    private struct BikeAvailabilityEntry: Decodable {
        struct Detail: Decodable {
            var ElectricBikes: Int?
        }
        var StationUID: String?
        var AvailableRentBikes: Int?
        var AvailableReturnBikes: Int?
        var AvailableRentBikesDetail: Detail?
    }

    static func bike(keyword: String, cityRaw: String) async -> BikeInfo? {
        let query = keyword.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return nil }
        // 同捷運：contains filter 線上不允許，抓全量清單本機比對（台／臺容錯）
        let stationURL = "\(metroBase)/bike/Station/City/\(cityRaw)?$format=JSON"
        guard let stations = try? await fetch([BikeStationEntry].self, urlString: stationURL)
        else {
            return nil
        }
        let matched = stations.filter {
            normalized($0.StationName?.text ?? "").contains(normalized(query))
        }
        guard !matched.isEmpty else { return nil }
        let top = Array(matched.prefix(3))
        let uids = top.compactMap { $0.StationUID }
        guard !uids.isEmpty else { return nil }
        let filter = encodedFilter(uids.map { "StationUID eq '\($0)'" }.joined(separator: " or "))
        let availabilityURL = "\(metroBase)/bike/Availability/City/\(cityRaw)?$format=JSON&$filter=\(filter)"
        guard let availability = try? await fetch([BikeAvailabilityEntry].self,
                                                  urlString: availabilityURL) else {
            return nil
        }
        let byUID = Dictionary(uniqueKeysWithValues:
            availability.compactMap { entry in
                entry.StationUID.map { ($0, entry) }
            })
        let result: [(name: String, rent: Int, returnCount: Int, electric: Int)] =
            top.compactMap { station in
                guard let uid = station.StationUID, let avail = byUID[uid] else { return nil }
                var name = station.StationName?.text ?? ""
                for prefix in ["YouBike2.0_", "YouBike1.0_", "YouBike_"] {
                    if name.hasPrefix(prefix) {
                        name = String(name.dropFirst(prefix.count))
                        break
                    }
                }
                return (name: name, rent: avail.AvailableRentBikes ?? 0,
                        returnCount: avail.AvailableReturnBikes ?? 0,
                        electric: avail.AvailableRentBikesDetail?.ElectricBikes ?? 0)
            }
        guard !result.isEmpty else { return nil }
        return BikeInfo(stations: result)
    }
}

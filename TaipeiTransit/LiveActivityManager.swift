import Foundation
import ActivityKit

/// Live Activity（動態島）管理：公車到站／捷運下一班二選一，同時只保留一個。
///
/// 啟動當下先抓一次最新 ETA／下一班再開始倒數；App 回前景時重新抓 API 更新。
/// 背景無推播，倒數靠系統 timer 本地進行，文案不宣稱背景即時更新。
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private init() {}

    /// 回前景刷新需要的識別資訊（存 UserDefaults，App 重啟也找得回來）
    private struct PendingInfo: Codable {
        var kind: String            // bus / metro
        var routeName: String?      // bus
        var cityRaw: String?        // bus
        var direction: Int?         // bus
        var stopUID: String?        // bus
        var stopID: String?         // bus
        var stopName: String?       // bus
        var systemRaw: String?      // metro
        var stationID: String?      // metro
        var destinationName: String? // metro
    }

    private var pending: PendingInfo? {
        get {
            UserDefaults.standard.data(forKey: "liveActivity.pending")
                .flatMap { try? JSONDecoder().decode(PendingInfo.self, from: $0) }
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "liveActivity.pending")
            } else {
                UserDefaults.standard.removeObject(forKey: "liveActivity.pending")
            }
        }
    }

    var isEnabledInSettings: Bool {
        UserDefaults.standard.bool(forKey: SettingsKeys.liveActivityEnabled)
    }

    private var autoEnd: Bool {
        UserDefaults.standard.bool(forKey: SettingsKeys.liveActivityAutoEnd)
    }

    var hasActiveActivity: Bool {
        !Activity<TransitActivityAttributes>.activities.isEmpty
    }

    /// 公車：加入動態島。先抓最新 ETA，抓到即時預估才啟動；回傳錯誤訊息（nil = 成功）。
    func startBus(routeName: String, city: City, direction: Int,
                  destination: String, stopUID: String?, stopID: String?,
                  stopName: String) async -> String? {
        guard isEnabledInSettings else {
            return "即時活動已在設定中關閉，請先到設定開啟。"
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return "系統未允許即時活動，請到 iPhone 設定開啟本 App 的即時活動。"
        }
        // 啟動當下先抓最新 ETA（即時資料不快取）
        let entries: [ETAEntry]
        do {
            entries = try await APIClient.shared.eta(routeName: routeName, city: city)
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "抓不到最新到站時間，請稍後再試。"
        }
        let match = entries.first {
            ($0.Direction ?? 0) == direction
                && (($0.StopUID != nil && $0.StopUID == stopUID)
                    || ($0.StopID != nil && $0.StopID == stopID)
                    || $0.StopName?.text == stopName)
        }
        guard let arrival = match?.arrivalDate else {
            return "目前這班沒有即時預估（可能尚未發車），無法加入動態島。"
        }
        let accent = AccentTheme(rawValue:
            UserDefaults.standard.string(forKey: SettingsKeys.accentTheme) ?? "") ?? .blue
        let attributes = TransitActivityAttributes(
            kind: "bus", title: routeName,
            subtitle: "往\(destination) · \(stopName)",
            colorHex: accent.hexString,
            deepLinkURL: Self.deepLink(host: "bus", items: [
                ("route", routeName), ("city", city.rawValue),
                ("direction", String(direction)), ("destination", destination),
                ("stopUID", stopUID), ("stopID", stopID), ("stopName", stopName)
            ]))
        let state = TransitActivityAttributes.ContentState(
            arrivalDate: arrival, statusText: "往\(destination)", updatedAt: Date())
        pending = PendingInfo(kind: "bus", routeName: routeName, cityRaw: city.rawValue,
                              direction: direction, stopUID: stopUID, stopID: stopID,
                              stopName: stopName, systemRaw: nil, stationID: nil,
                              destinationName: destination)
        return await start(attributes: attributes, state: state)
    }

    /// 捷運：加入動態島。先抓最新下一班（時刻表推導／進站中）再啟動。
    func startMetro(system: MetroSystem, stationID: String, stationName: String,
                    destinationName: String, lineColorHex: String?) async -> String? {
        guard isEnabledInSettings else {
            return "即時活動已在設定中關閉，請先到設定開啟。"
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return "系統未允許即時活動，請到 iPhone 設定開啟本 App 的即時活動。"
        }
        let trains: [NextTrain]
        do {
            trains = try await TransitAPI.shared.nextTrains(
                system: system, stationID: stationID, countPerDirection: 1)
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "抓不到最新下一班，請稍後再試。"
        }
        let match = trains.first {
            $0.destinationName == destinationName && $0.departureDate != nil
        } ?? trains.first { $0.departureDate != nil }
        guard let match, let arrival = match.departureDate else {
            return "目前查無下一班時間（可能末班已過或只有班距資料），無法加入動態島。"
        }
        let attributes = TransitActivityAttributes(
            kind: "metro", title: stationName,
            subtitle: "往\(match.destinationName)",
            colorHex: lineColorHex ?? "#6B7280",
            deepLinkURL: Self.deepLink(host: "metro", items: [
                ("system", system.rawValue), ("stationID", stationID),
                ("stationName", stationName), ("destination", match.destinationName)
            ]))
        let state = TransitActivityAttributes.ContentState(
            arrivalDate: arrival,
            statusText: match.isArriving ? "列車進站中" : "往\(match.destinationName)",
            updatedAt: Date())
        pending = PendingInfo(kind: "metro", routeName: nil, cityRaw: nil,
                              direction: nil, stopUID: nil, stopID: nil, stopName: nil,
                              systemRaw: system.rawValue, stationID: stationID,
                              destinationName: match.destinationName)
        return await start(attributes: attributes, state: state)
    }

    private static func deepLink(host: String,
                                 items: [(String, String?)]) -> String? {
        var components = URLComponents()
        components.scheme = "taipeitransit"
        components.host = host
        components.queryItems = items.compactMap { name, value in
            guard let value, !value.isEmpty else { return nil }
            return URLQueryItem(name: name, value: value)
        }
        return components.url?.absoluteString
    }

    private func start(attributes: TransitActivityAttributes,
                       state: TransitActivityAttributes.ContentState) async -> String? {
        // 同時只保留一個：先結束舊的
        for activity in Activity<TransitActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        do {
            let content = ActivityContent(state: state,
                                          staleDate: state.arrivalDate.addingTimeInterval(300))
            _ = try Activity.request(attributes: attributes, content: content,
                                     pushType: nil)
            return nil
        } catch {
            pending = nil
            return "啟動即時活動失敗：\(error.localizedDescription)"
        }
    }

    func endAll() async {
        for activity in Activity<TransitActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        pending = nil
    }

    /// App 回前景時呼叫：重新抓 API 更新到站時間；已到站則顯示後依設定結束。
    func refreshOnForeground() async {
        guard let info = pending,
              let activity = Activity<TransitActivityAttributes>.activities.first
        else { return }
        let current = activity.content.state

        // 已過到站時間：標示已到站，設定自動結束就結束（保留 1 分鐘讓使用者看到）
        if current.arrivalDate <= Date() {
            let arrived = TransitActivityAttributes.ContentState(
                arrivalDate: current.arrivalDate, statusText: "已到站",
                updatedAt: Date())
            if autoEnd {
                await activity.end(ActivityContent(state: arrived, staleDate: nil),
                                   dismissalPolicy: .after(Date().addingTimeInterval(60)))
                pending = nil
            } else {
                await activity.update(ActivityContent(state: arrived, staleDate: nil))
            }
            return
        }

        // 還沒到：抓最新資料更新倒數目標
        var newArrival: Date?
        var newStatus: String?
        if info.kind == "bus", let routeName = info.routeName,
           let city = City(rawValue: info.cityRaw ?? "") {
            if let entries = try? await APIClient.shared.eta(routeName: routeName, city: city) {
                let match = entries.first {
                    ($0.Direction ?? 0) == (info.direction ?? 0)
                        && (($0.StopUID != nil && $0.StopUID == info.stopUID)
                            || ($0.StopID != nil && $0.StopID == info.stopID)
                            || $0.StopName?.text == info.stopName)
                }
                newArrival = match?.arrivalDate
                if let destination = info.destinationName {
                    newStatus = "往\(destination)"
                }
            }
        } else if info.kind == "metro",
                  let system = MetroSystem(rawValue: info.systemRaw ?? ""),
                  let stationID = info.stationID {
            if let trains = try? await TransitAPI.shared.nextTrains(
                system: system, stationID: stationID, countPerDirection: 1) {
                let match = trains.first {
                    $0.destinationName == info.destinationName && $0.departureDate != nil
                }
                newArrival = match?.departureDate
                if let match {
                    newStatus = match.isArriving ? "列車進站中" : "往\(match.destinationName)"
                }
            }
        }
        guard let newArrival else { return }
        let updated = TransitActivityAttributes.ContentState(
            arrivalDate: newArrival,
            statusText: newStatus ?? current.statusText,
            updatedAt: Date())
        await activity.update(ActivityContent(
            state: updated, staleDate: newArrival.addingTimeInterval(300)))
    }
}

import Foundation
import CoreLocation

/// 收藏 / 最近查詢 / 通勤卡片的本機持久化（UserDefaults + Codable）
@MainActor
final class UserStore: ObservableObject {
    @Published var favorites: [RouteSummary] { didSet { save(favorites, key: "favorites") } }
    @Published var recents: [RouteSummary] { didSet { save(recents, key: "recents") } }
    @Published var pins: [CommutePin] { didSet { save(pins, key: "commutePins") } }

    init() {
        favorites = Self.load([RouteSummary].self, key: "favorites") ?? []
        recents = Self.load([RouteSummary].self, key: "recents") ?? []
        pins = Self.load([CommutePin].self, key: "commutePins") ?? []
    }

    func isFavorite(_ summary: RouteSummary) -> Bool {
        favorites.contains { $0.id == summary.id }
    }

    func toggleFavorite(_ summary: RouteSummary) {
        if isFavorite(summary) {
            favorites.removeAll { $0.id == summary.id }
        } else {
            favorites.insert(summary, at: 0)
        }
    }

    func recordRecent(_ summary: RouteSummary) {
        recents.removeAll { $0.id == summary.id }
        recents.insert(summary, at: 0)
        if recents.count > 5 { recents = Array(recents.prefix(5)) }
    }

    func isPinned(_ pin: CommutePin) -> Bool {
        pins.contains { $0.id == pin.id }
    }

    func togglePin(_ pin: CommutePin) {
        if isPinned(pin) {
            pins.removeAll { $0.id == pin.id }
        } else {
            pins.insert(pin, at: 0)
        }
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// 使用者定位（最近站牌提示 / 地圖顯示）
@MainActor
final class LocationManager: NSObject, ObservableObject {
    @Published var location: CLLocation?
    @Published var authorized = false
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func requestIfNeeded() {
        authorizationStatus = manager.authorizationStatus
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            authorized = true
            manager.startUpdatingLocation()
        default:
            authorized = false
        }
    }
}

extension LocationManager: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            authorizationStatus = manager.authorizationStatus
            switch manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways:
                authorized = true
                manager.startUpdatingLocation()
            default:
                authorized = false
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor in
            location = latest
        }
    }
}

// MARK: - 捷運 / YouBike 收藏（與公車收藏同一個 UserStore 管理）

struct MetroFavorite: Identifiable, Hashable, Codable {
    var systemRaw: String   // TRTC / NTMC
    var stationID: String
    var name: String
    var id: String { "\(systemRaw)|\(stationID)" }
}

struct BikeFavorite: Identifiable, Hashable, Codable {
    var cityRaw: String     // Taipei / NewTaipei
    var stationUID: String
    var name: String
    // 站點資訊（新版收藏時一併存，舊收藏解碼為 nil 仍可用）：
    // 收藏列／詳情不用再下載全量站名清單就能顯示
    var address: String?
    var capacity: Int?
    var latitude: Double?
    var longitude: Double?
    var id: String { "\(cityRaw)|\(stationUID)" }

    var station: BikeStation {
        BikeStation(cityRaw: cityRaw, stationUID: stationUID,
                    stationID: stationUID, name: name, address: address,
                    capacity: capacity, latitude: latitude, longitude: longitude)
    }
}

extension UserStore {
    // 用 computed + UserDefaults 直接存取，避免改動既有 @Published 初始化順序；
    // 變更時手動發 objectWillChange 讓畫面更新。
    var metroFavorites: [MetroFavorite] {
        get { Self.load([MetroFavorite].self, key: "metroFavorites") ?? [] }
        set {
            objectWillChange.send()
            save(newValue, key: "metroFavorites")
        }
    }

    var bikeFavorites: [BikeFavorite] {
        get { Self.load([BikeFavorite].self, key: "bikeFavorites") ?? [] }
        set {
            objectWillChange.send()
            save(newValue, key: "bikeFavorites")
        }
    }

    func isMetroFavorite(systemRaw: String, stationID: String) -> Bool {
        metroFavorites.contains { $0.systemRaw == systemRaw && $0.stationID == stationID }
    }

    func toggleMetroFavorite(_ favorite: MetroFavorite) {
        var list = metroFavorites
        if list.contains(where: { $0.id == favorite.id }) {
            list.removeAll { $0.id == favorite.id }
        } else {
            list.insert(favorite, at: 0)
        }
        metroFavorites = list
    }

    func isBikeFavorite(cityRaw: String, stationUID: String) -> Bool {
        bikeFavorites.contains { $0.cityRaw == cityRaw && $0.stationUID == stationUID }
    }

    func toggleBikeFavorite(_ favorite: BikeFavorite) {
        var list = bikeFavorites
        if list.contains(where: { $0.id == favorite.id }) {
            list.removeAll { $0.id == favorite.id }
        } else {
            list.insert(favorite, at: 0)
        }
        bikeFavorites = list
    }

    /// 設定頁「清除最近查詢」
    func clearRecents() {
        recents = []
    }

    /// 設定頁「清除所有收藏」（公車路線 + 捷運站 + YouBike 站；通勤卡保留）
    func clearAllFavorites() {
        favorites = []
        metroFavorites = []
        bikeFavorites = []
    }
}

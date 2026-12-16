import SwiftUI

@main
struct TaipeiTransitApp: App {
    @AppStorage(SettingsKeys.appearanceMode) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(SettingsKeys.accentTheme) private var accentRaw = AccentTheme.blue.rawValue
    @StateObject private var store = UserStore()
    @StateObject private var locationManager = LocationManager()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        SettingsKeys.registerDefaults()
        // 背景預熱兩個 API 連線，第一次搜尋不用等 TLS 握手
        APIClient.prewarmConnections()
    }

    private var mode: AppearanceMode {
        AppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    private var accentTheme: AccentTheme {
        AccentTheme(rawValue: accentRaw) ?? .blue
    }

    var body: some Scene {
        WindowGroup {
            RootView(mode: mode, accentTheme: accentTheme)
                .environmentObject(store)
                .environmentObject(locationManager)
                .preferredColorScheme(mode.preferredColorScheme)
                .onChange(of: scenePhase) { _, phase in
                    // 回前景時重新抓 API 更新動態島到站時間（背景無推播）
                    if phase == .active {
                        Task { await LiveActivityManager.shared.refreshOnForeground() }
                    }
                }
        }
    }
}

private struct RootView: View {
    let mode: AppearanceMode
    let accentTheme: AccentTheme
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedTab: AppTab
    @State private var deepLinkBus: RouteDestination?
    @State private var deepLinkMetro: MetroStationGroup?

    init(mode: AppearanceMode, accentTheme: AccentTheme) {
        self.mode = mode
        self.accentTheme = accentTheme
        // 預設開啟分頁（設定頁可改，下次開啟生效）
        let raw = UserDefaults.standard.string(forKey: SettingsKeys.defaultTab) ?? ""
        _selectedTab = State(initialValue: AppTab(rawValue: raw) ?? .home)
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            DashboardView(selectedTab: $selectedTab)
                .tabItem { Label(AppTab.home.title, systemImage: AppTab.home.symbol) }
                .tag(AppTab.home)
            BusHomeView(deepLinkDestination: $deepLinkBus)
                .tabItem { Label(AppTab.bus.title, systemImage: AppTab.bus.symbol) }
                .tag(AppTab.bus)
            MetroHomeView(deepLinkGroup: $deepLinkMetro)
                .tabItem { Label(AppTab.metro.title, systemImage: AppTab.metro.symbol) }
                .tag(AppTab.metro)
            BikeHomeView()
                .tabItem { Label(AppTab.bike.title, systemImage: AppTab.bike.symbol) }
                .tag(AppTab.bike)
            SettingsView()
                .tabItem { Label(AppTab.settings.title, systemImage: AppTab.settings.symbol) }
                .tag(AppTab.settings)
        }
        .tint(Palette.make(mode: mode, colorScheme: colorScheme,
                           accentTheme: accentTheme).accent)
        .environment(\.palette, Palette.make(mode: mode, colorScheme: colorScheme,
                                             accentTheme: accentTheme))
        .environment(\.activeTab, selectedTab)
        .onOpenURL { url in
            handleDeepLink(url)
        }
    }

    /// 動態島／鎖定畫面點入：taipeitransit://bus?... 或 taipeitransit://metro?...
    private func handleDeepLink(_ url: URL) {
        guard url.scheme == "taipeitransit",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return }
        let query = Dictionary(uniqueKeysWithValues:
            (components.queryItems ?? []).compactMap { item in
                item.value.map { (item.name, $0) }
            })
        switch components.host {
        case "bus":
            guard let route = query["route"], !route.isEmpty else { return }
            selectedTab = .bus
            deepLinkBus = RouteDestination(
                summary: RouteSummary(
                    routeName: route,
                    cityRaw: query["city"] ?? City.taipei.rawValue,
                    departure: "",
                    destination: query["destination"] ?? ""),
                initialDirection: query["direction"].flatMap(Int.init),
                focusStopUID: query["stopUID"],
                focusStopID: query["stopID"],
                focusStopName: query["stopName"])
        case "metro":
            guard let stationID = query["stationID"],
                  let stationName = query["stationName"] else { return }
            selectedTab = .metro
            deepLinkMetro = MetroStationGroup(
                name: stationName,
                stations: [MetroStation(
                    systemRaw: query["system"] ?? MetroSystem.trtc.rawValue,
                    stationID: stationID, name: stationName,
                    address: nil, latitude: nil, longitude: nil)])
        default:
            break
        }
    }
}

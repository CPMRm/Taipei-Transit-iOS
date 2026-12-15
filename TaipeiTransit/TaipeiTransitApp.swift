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
            BusHomeView()
                .tabItem { Label(AppTab.bus.title, systemImage: AppTab.bus.symbol) }
                .tag(AppTab.bus)
            MetroHomeView()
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
    }
}

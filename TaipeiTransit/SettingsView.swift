import SwiftUI

/// 設定分頁：每個設定都真的生效（@AppStorage 持久化，各頁讀取套用）。
struct SettingsView: View {
    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore

    @AppStorage(SettingsKeys.appearanceMode) private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(SettingsKeys.accentTheme) private var accentRaw = AccentTheme.blue.rawValue
    @AppStorage(SettingsKeys.defaultTab) private var defaultTabRaw = AppTab.home.rawValue
    @AppStorage(SettingsKeys.homeShowPins) private var homeShowPins = true
    @AppStorage(SettingsKeys.homeShowMetro) private var homeShowMetro = true
    @AppStorage(SettingsKeys.homeShowBike) private var homeShowBike = true
    @AppStorage(SettingsKeys.homeShowAlerts) private var homeShowAlerts = true
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.nearbyRadiusMeters) private var nearbyRadius = 500
    @AppStorage(SettingsKeys.bikeLowThreshold) private var bikeLowThreshold = 2
    @AppStorage(SettingsKeys.etaDisplayMode) private var etaDisplayRaw = ETADisplayMode.minutes.rawValue
    @AppStorage(SettingsKeys.metroNextCount) private var metroNextCount = 3
    @AppStorage(SettingsKeys.liveActivityEnabled) private var liveActivityEnabled = true
    @AppStorage(SettingsKeys.liveActivityAutoEnd) private var liveActivityAutoEnd = true

    @State private var showClearFavoritesConfirm = false
    @State private var showResetConfirm = false
    @State private var actionMessage: String?
    @State private var busAPIStatus: String?
    @State private var metroAPIStatus: String?
    @State private var isCheckingAPI = false

    private var accentTheme: AccentTheme {
        AccentTheme(rawValue: accentRaw) ?? .blue
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    appearanceSection
                    generalSection
                    realtimeSection
                    liveActivitySection
                    dataSection
                    aboutSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .background(AmbientBackground(palette: palette))
            .onAppear {
                // 舊版存的 15 秒刷新已低於 TDX 免費上限，遷移到 30 秒
                if refreshInterval > 0 && refreshInterval < 30 { refreshInterval = 30 }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.large)
            .confirmationDialog("清除所有收藏？", isPresented: $showClearFavoritesConfirm,
                                titleVisibility: .visible) {
                Button("清除收藏", role: .destructive) {
                    store.clearAllFavorites()
                    actionMessage = "已清除公車、捷運與 YouBike 收藏（通勤卡保留）。"
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("公車路線、捷運站、YouBike 站收藏都會清掉，通勤卡片不受影響。")
            }
            .confirmationDialog("還原所有設定？", isPresented: $showResetConfirm,
                                titleVisibility: .visible) {
                Button("還原設定", role: .destructive) {
                    SettingsKeys.resetAll()
                    actionMessage = "已還原所有設定為預設值。"
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("外觀、主題色、首頁區塊、更新間隔等都會回到預設；收藏與通勤卡不受影響。")
            }
            .alert("設定", isPresented: Binding(
                get: { actionMessage != nil },
                set: { if !$0 { actionMessage = nil } })) {
                Button("好", role: .cancel) { actionMessage = nil }
            } message: {
                Text(actionMessage ?? "")
            }
        }
    }

    // MARK: 外觀

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "外觀", systemImage: "paintpalette.fill", palette: palette)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(AppearanceMode.allCases) { mode in
                    appearanceCard(mode)
                }
            }
            settingsCard {
                settingRow(title: "主題色", detail: "按鈕、徽章與重點文字的顏色") {
                    HStack(spacing: 10) {
                        ForEach(AccentTheme.allCases) { theme in
                            Button {
                                accentRaw = theme.rawValue
                            } label: {
                                VStack(spacing: 5) {
                                    Circle()
                                        .fill(theme.lightAccent)
                                        .frame(width: 30, height: 30)
                                        .overlay(
                                            Circle().stroke(
                                                accentTheme == theme
                                                    ? palette.primaryText : Color.clear,
                                                lineWidth: 2.5)
                                        )
                                    Text(theme.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.primaryText)
                                }
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("主題色\(theme.title)")
                            .accessibilityAddTraits(accentTheme == theme ? [.isSelected] : [])
                        }
                    }
                }
            }
        }
    }

    private func appearanceCard(_ mode: AppearanceMode) -> some View {
        let isSelected = appearanceRaw == mode.rawValue
        let scene = Palette.make(mode: mode == .system ? .light : mode,
                                 colorScheme: .dark, accentTheme: accentTheme)
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                appearanceRaw = mode.rawValue
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topLeading) {
                    scene.background
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(scene.accentDeep)
                            .frame(width: 30, height: 16)
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(scene.cardElevated)
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(scene.border, lineWidth: 1))
                            .frame(height: 24)
                    }
                    .padding(10)
                }
                .frame(height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(palette.border, lineWidth: 0.8))

                HStack(spacing: 6) {
                    Image(systemName: mode.symbol)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(palette.accent)
                    Text(mode.title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.body.weight(.bold))
                            .foregroundStyle(palette.accent)
                    }
                }
                Text(mode.detail)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(palette, cornerRadius: 18, elevated: true, interactive: true)
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isSelected ? palette.accent : Color.clear, lineWidth: 2.2))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(mode.title)，\(mode.detail)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: 一般

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "一般", systemImage: "gearshape.fill", palette: palette)
            settingsCard {
                settingRow(title: "預設開啟分頁", detail: "下次開啟 App 時先顯示的分頁") {
                    Picker("預設開啟分頁", selection: $defaultTabRaw) {
                        ForEach(AppTab.allCases) { tab in
                            Text(tab.title).tag(tab.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(palette.accent)
                }
                divider
                toggleRow(title: "首頁顯示通勤卡片", isOn: $homeShowPins)
                divider
                toggleRow(title: "首頁顯示附近捷運", isOn: $homeShowMetro)
                divider
                toggleRow(title: "首頁顯示附近 YouBike", isOn: $homeShowBike)
                divider
                toggleRow(title: "首頁顯示營運通告", isOn: $homeShowAlerts)
            }
        }
    }

    // MARK: 即時資料

    private var realtimeSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "即時資料", systemImage: "bolt.fill", palette: palette)
            settingsCard {
                settingRow(title: "自動更新間隔",
                           detail: "到站時間、下一班、車數重新抓取的頻率") {
                    Picker("自動更新間隔", selection: $refreshInterval) {
                        Text("30 秒").tag(30)
                        Text("60 秒").tag(60)
                        Text("關閉").tag(0)
                    }
                    .pickerStyle(.menu)
                    .tint(palette.accent)
                }
                divider
                settingRow(title: "附近搜尋半徑",
                           detail: "附近站牌、YouBike 的搜尋範圍") {
                    Picker("附近搜尋半徑", selection: $nearbyRadius) {
                        Text("300 公尺").tag(300)
                        Text("500 公尺").tag(500)
                        Text("1000 公尺").tag(1000)
                    }
                    .pickerStyle(.menu)
                    .tint(palette.accent)
                }
                divider
                settingRow(title: "YouBike 低車量提醒",
                           detail: "可借或可還小於等於此數時標示提醒") {
                    Picker("低車量門檻", selection: $bikeLowThreshold) {
                        ForEach(0...5, id: \.self) { value in
                            Text("\(value) 輛").tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(palette.accent)
                }
                divider
                settingRow(title: "公車到站顯示",
                           detail: "顯示幾分鐘後，或預估到站時刻") {
                    Picker("公車到站顯示", selection: $etaDisplayRaw) {
                        ForEach(ETADisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(palette.accent)
                }
                divider
                settingRow(title: "捷運下一班顯示班數",
                           detail: "站頁每個方向列出的班次數") {
                    Picker("顯示班數", selection: $metroNextCount) {
                        ForEach(1...5, id: \.self) { value in
                            Text("\(value) 班").tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(palette.accent)
                }
            }
            Text("即時資料每次更新都直接抓 API，不拿舊快取假裝最新；站名、路線等靜態資料才會快取，搜尋因此穩定不撞限流。")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
        }
    }

    // MARK: 動態島 / 小工具

    private var liveActivitySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "動態島與小工具", systemImage: "iphone.gen3",
                          palette: palette)
            settingsCard {
                toggleRow(title: "啟用即時活動（動態島）", isOn: $liveActivityEnabled)
                divider
                toggleRow(title: "到站後自動結束", isOn: $liveActivityAutoEnd)
                divider
                settingRow(title: "結束目前的即時活動",
                           detail: "立刻移除動態島／鎖定畫面的倒數") {
                    Button("結束") {
                        Task {
                            await LiveActivityManager.shared.endAll()
                            actionMessage = "已結束目前的即時活動。"
                        }
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.accent)
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
            Text("在通勤卡片長按、公車路線頁站牌旁、或捷運站頁方向卡點「動態島」即可啟動。倒數依預估到站時間在本地進行，回到 App 會重新抓最新資料更新；背景無法即時刷新。桌面小工具：長按桌面加入「雙北交通」，長按小工具編輯可填公車路線、捷運站與 YouBike 站名。")
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 資料管理

    private var dataSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "資料管理", systemImage: "externaldrive.fill",
                          palette: palette)
            settingsCard {
                settingRow(title: "收藏與通勤卡",
                           detail: "公車收藏 \(store.favorites.count) · 捷運收藏 \(store.metroFavorites.count) · YouBike 收藏 \(store.bikeFavorites.count) · 通勤卡 \(store.pins.count)") {
                    EmptyView()
                }
                divider
                settingRow(title: "清除最近查詢",
                           detail: "清掉公車最近查詢 \(store.recents.count) 筆") {
                    Button("清除") {
                        store.clearRecents()
                        actionMessage = "已清除最近查詢。"
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.accent)
                    .frame(minWidth: 44, minHeight: 44)
                }
                divider
                settingRow(title: "清除所有收藏",
                           detail: "公車、捷運、YouBike 收藏全清（通勤卡保留）") {
                    Button("清除", role: .destructive) {
                        showClearFavoritesConfirm = true
                    }
                    .font(.subheadline.weight(.bold))
                    .frame(minWidth: 44, minHeight: 44)
                }
                divider
                settingRow(title: "清除快取",
                           detail: "站名清單與靜態資料快取，下次查詢重新抓") {
                    Button("清除") {
                        APIClient.clearCache()
                        TransitAPI.clearCache()
                        actionMessage = "已清除快取，下次查詢會重新抓取資料。"
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.accent)
                    .frame(minWidth: 44, minHeight: 44)
                }
                divider
                settingRow(title: "API 連線狀態",
                           detail: apiStatusDetail) {
                    if isCheckingAPI {
                        ProgressView().tint(palette.accent)
                            .frame(minWidth: 44, minHeight: 44)
                    } else {
                        Button("檢查") {
                            Task { await checkAPI() }
                        }
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.accent)
                        .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
        }
    }

    private var apiStatusDetail: String {
        let bus = busAPIStatus ?? "公車 API 未檢查"
        let metro = metroAPIStatus ?? "捷運／YouBike API 未檢查"
        return "\(bus)；\(metro)"
    }

    private func checkAPI() async {
        isCheckingAPI = true
        async let bus = APIClient.shared.healthCheck()
        async let metro = TransitAPI.shared.healthCheck()
        busAPIStatus = await bus ? "公車 API 正常" : "公車 API 無回應"
        metroAPIStatus = await metro ? "捷運／YouBike API 正常" : "捷運／YouBike API 無回應"
        isCheckingAPI = false
    }

    // MARK: 關於

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "關於", systemImage: "info.circle.fill", palette: palette)
            settingsCard {
                HStack(spacing: 14) {
                    Image(systemName: "tram.fill")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 50, height: 50)
                        .background(palette.accentDeep)
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("雙北交通 v\(appVersion)")
                            .font(.body.weight(.bold))
                            .foregroundStyle(palette.primaryText)
                        Text("公車、捷運、YouBike 整合查詢。資料來源：交通部 TDX，經既有 API proxy 取得。捷運下一班依時刻表推導，非即時 GPS。")
                            .font(.footnote)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                divider
                settingRow(title: "還原所有設定", detail: "回到預設值，收藏不受影響") {
                    Button("還原", role: .destructive) {
                        showResetConfirm = true
                    }
                    .font(.subheadline.weight(.bold))
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    // MARK: 共用列

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(palette, cornerRadius: 20)
    }

    private var divider: some View {
        Divider().overlay(palette.border)
    }

    private func settingRow<Accessory: View>(title: String, detail: String,
                                             @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            accessory()
        }
        .padding(.vertical, 10)
        .frame(minHeight: 52)
    }

    private func toggleRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(palette.primaryText)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(palette.accent)
        }
        .padding(.vertical, 10)
        .frame(minHeight: 52)
    }
}

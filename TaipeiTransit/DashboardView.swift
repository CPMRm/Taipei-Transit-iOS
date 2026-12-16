import SwiftUI
import CoreLocation

/// 整合首頁：通勤卡（公車 ETA）+ 附近捷運下一班 + 附近 YouBike + 營運通告。
/// 即時資料每次顯示／刷新都打 API；區塊顯示由設定開關控制。
struct DashboardView: View {
    @Binding var selectedTab: AppTab

    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore
    @EnvironmentObject private var locationManager: LocationManager
    @Environment(\.openURL) private var openURL
    @AppStorage(SettingsKeys.homeShowPins) private var showPins = true
    @AppStorage(SettingsKeys.homeShowMetro) private var showMetro = true
    @AppStorage(SettingsKeys.homeShowBike) private var showBike = true
    @AppStorage(SettingsKeys.homeShowAlerts) private var showAlerts = true
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.nearbyRadiusMeters) private var nearbyRadius = 500
    @AppStorage(SettingsKeys.bikeLowThreshold) private var bikeLowThreshold = 2
    @AppStorage(SettingsKeys.etaDisplayMode) private var etaDisplayRaw = ETADisplayMode.minutes.rawValue
    @AppStorage(SettingsKeys.liveActivityEnabled) private var liveActivityEnabled = true

    @State private var pinETA: [String: String] = [:]
    @State private var pinArrival: [String: Date] = [:]
    @State private var nearestMetro: (station: MetroStation, distance: Double)?
    @State private var metroGroup: MetroStationGroup?
    @State private var metroNext: [NextTrain] = []
    @State private var metroError: String?
    @State private var nearbyBikes: [NearbyBikeItem] = []
    @State private var bikeError: String?
    @State private var bikeAvailabilityFailed = false
    @State private var busAlerts: [AlertEntry] = []
    @State private var metroAlerts: [MetroAlert] = []
    @State private var alertsLoaded = false
    @State private var alertsFailed = false
    @State private var metroAlertsFailed = false
    @State private var alertsExpanded = false
    @State private var liveActivityMessage: String?
    @State private var lastUpdated: Date?
    @State private var hasLoadedOnce = false

    private var etaMode: ETADisplayMode {
        ETADisplayMode(rawValue: etaDisplayRaw) ?? .minutes
    }

    private var locationKey: String {
        guard let location = locationManager.location else {
            return locationManager.isDenied ? "denied" : "none"
        }
        return String(format: "%.3f,%.3f",
                      location.coordinate.latitude, location.coordinate.longitude)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    quickEntry
                    if locationManager.isDenied && (showMetro || showBike) {
                        LocationPromptCard(
                            message: "允許定位後，首頁會顯示附近捷運站下一班與 YouBike 車數。",
                            palette: palette) {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        }
                    }
                    if showPins { pinsSection }
                    if showMetro { metroSection }
                    if showBike { bikeSection }
                    if showAlerts { alertsSection }
                    if let lastUpdated {
                        Text("更新 \(lastUpdated.formatted(date: .omitted, time: .standard))"
                             + (refreshInterval > 0 ? " · 每 \(refreshInterval) 秒自動更新" : " · 自動更新已關閉"))
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .background(AmbientBackground(palette: palette))
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: RouteDestination.self) { destination in
                RouteView(summary: destination.summary,
                          initialDirection: destination.initialDirection,
                          focusStopUID: destination.focusStopUID,
                          focusStopID: destination.focusStopID,
                          focusStopName: destination.focusStopName)
            }
            .navigationDestination(for: MetroStationGroup.self) { group in
                MetroStationView(group: group)
            }
            .navigationDestination(for: BikeStation.self) { station in
                BikeStationView(station: station)
            }
            .refreshable { await loadAll() }
            .task(id: locationKey) {
                // 背景分頁不因位置更新打 API
                if selectedTab == .home, locationManager.location != nil {
                    await loadNearby()
                }
            }
            .task(id: "\(selectedTab == .home)-\(refreshInterval)") {
                // 只有首頁被選取時才載入/自動刷新；切回來立即更新一次
                guard selectedTab == .home else { return }
                locationManager.requestIfNeeded()
                if hasLoadedOnce {
                    await loadPinETA()
                    await loadNearby()
                } else {
                    hasLoadedOnce = true
                    await loadAll()
                }
                await refreshLoop(intervalSeconds: refreshInterval) {
                    await loadPinETA()
                    await loadNearby()
                }
            }
            .alert("動態島", isPresented: Binding(
                get: { liveActivityMessage != nil },
                set: { if !$0 { liveActivityMessage = nil } })) {
                Button("好", role: .cancel) { liveActivityMessage = nil }
            } message: {
                Text(liveActivityMessage ?? "")
            }
        }
    }

    // MARK: 品牌區 / 快速入口

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "tram.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(palette.accentDeep)
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(greetingText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text("雙北交通")
                    .font(.title.weight(.heavy))
                    .foregroundStyle(palette.primaryText)
                Text(todayText)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
            }
            Spacer()
        }
        .padding(.top, 6)
    }

    private var quickEntry: some View {
        HStack(spacing: 12) {
            quickButton(tab: .bus, title: "公車", symbol: "bus.fill")
            quickButton(tab: .metro, title: "捷運", symbol: "tram.fill")
            quickButton(tab: .bike, title: "YouBike", symbol: "bicycle")
        }
    }

    private func quickButton(tab: AppTab, title: String, symbol: String) -> some View {
        Button {
            selectedTab = tab
        } label: {
            VStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(palette.accent)
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.primaryText)
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassCard(palette, cornerRadius: 18, interactive: true)
        .accessibilityLabel("前往\(title)分頁")
    }

    private var greetingText: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<11: return "早安"
        case 11..<14: return "午安"
        case 14..<18: return "下午好"
        case 18..<23: return "晚安"
        default: return "夜深了"
        }
    }

    private var todayText: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "M月d日 EEEE"
        return formatter.string(from: Date()) + " · 公車 · 捷運 · YouBike"
    }

    // MARK: 通勤卡片

    private var pinsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "通勤卡片", systemImage: "pin.fill",
                          trailing: store.pins.isEmpty ? nil
                              : (refreshInterval > 0 ? "每 \(refreshInterval) 秒更新" : nil),
                          palette: palette)
            if store.pins.isEmpty {
                EmptyHintCard(systemImage: "pin",
                              title: "把常搭的站牌釘在這裡",
                              message: "到公車分頁進路線頁，點站牌右邊的圖釘，這裡就會即時顯示到站時間。",
                              palette: palette)
            } else {
                ForEach(store.pins) { pin in
                    pinCard(pin)
                }
            }
        }
    }

    private func pinCard(_ pin: CommutePin) -> some View {
        NavigationLink(value: RouteDestination(
            summary: RouteSummary(routeName: pin.routeName, cityRaw: pin.cityRaw,
                                  departure: "", destination: pin.destination),
            initialDirection: pin.direction)) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(pin.routeName)
                            .font(.title2.weight(.heavy))
                            .foregroundStyle(.white)
                        Text("往\(pin.destination)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.92))
                            .lineLimit(1)
                    }
                    HStack(spacing: 5) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.caption.weight(.bold))
                        Text("\(pin.stopName) · \(pin.city.displayName)")
                            .font(.footnote)
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.white.opacity(0.82))
                }
                Spacer(minLength: 8)
                ETAPill(text: pinETA[pin.id] ?? "讀取中…", palette: palette,
                        onGradient: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.accentDeep)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            if liveActivityEnabled {
                Button {
                    Task { await addPinToLiveActivity(pin) }
                } label: {
                    Label("加入動態島", systemImage: "iphone.gen3.radiowaves.left.and.right")
                }
            }
            Button(role: .destructive) {
                store.togglePin(pin)
            } label: {
                Label("取消釘選", systemImage: "pin.slash")
            }
        }
        .accessibilityHint("長按可加入動態島或取消釘選")
    }

    private func addPinToLiveActivity(_ pin: CommutePin) async {
        let message = await LiveActivityManager.shared.startBus(
            routeName: pin.routeName, city: pin.city, direction: pin.direction,
            destination: pin.destination, stopUID: pin.stopUID, stopID: pin.stopID,
            stopName: pin.stopName)
        liveActivityMessage = message
            ?? "已加入動態島。倒數依預估到站時間本地進行，回到 App 會重新抓最新 ETA 更新。"
    }

    // MARK: 附近捷運

    private var metroSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "附近捷運", systemImage: "tram.fill",
                          trailing: nearestMetro.map { distanceText($0.distance) },
                          palette: palette)
            if locationManager.isDenied {
                EmptyHintCard(systemImage: "location.slash",
                              title: "定位未開啟",
                              message: "開啟定位後顯示最近捷運站與下一班；也可以直接到捷運分頁搜尋。",
                              palette: palette)
            } else if let metroError {
                RetryErrorCard(message: metroError, palette: palette) {
                    Task { await loadNearby() }
                }
            } else if let nearestMetro, let metroGroup {
                NavigationLink(value: metroGroup) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Text("\(nearestMetro.station.name)站")
                                .font(.title3.weight(.heavy))
                                .foregroundStyle(palette.primaryText)
                            Text("\(nearestMetro.station.system.shortName) \(nearestMetro.station.stationID)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.secondaryText)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.secondaryText)
                        }
                        if metroNext.isEmpty {
                            Text("下一班查詢中…")
                                .font(.subheadline)
                                .foregroundStyle(palette.secondaryText)
                        } else {
                            ForEach(Array(metroNext.prefix(2))) { train in
                                HStack(spacing: 8) {
                                    Text(train.destinationName.isEmpty
                                         ? train.lineID : "往\(train.destinationName)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.primaryText)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(train.timeText)
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(train.isArriving
                                                         ? Color(hex: 0x16A34A) : palette.accent)
                                }
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .cardSurface(palette, cornerRadius: 20, elevated: true)
            } else {
                loadingCard(locationManager.location == nil ? "定位中…" : "尋找附近捷運站中…")
            }
        }
    }

    // MARK: 附近 YouBike

    private var bikeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "附近 YouBike", systemImage: "bicycle",
                          trailing: nearbyBikes.isEmpty ? nil : "即時車數",
                          palette: palette)
            if locationManager.isDenied {
                EmptyHintCard(systemImage: "location.slash",
                              title: "定位未開啟",
                              message: "開啟定位後顯示附近站點車數；也可以直接到 YouBike 分頁搜尋。",
                              palette: palette)
            } else if let bikeError {
                RetryErrorCard(message: bikeError, palette: palette) {
                    Task { await loadNearby() }
                }
            } else if nearbyBikes.isEmpty {
                loadingCard(locationManager.location == nil ? "定位中…" : "尋找附近站點中…")
            } else {
                ForEach(nearbyBikes) { item in
                    BikeStationRow(station: item.station, distance: item.distance,
                                   availability: item.availability,
                                   availabilityFailed: bikeAvailabilityFailed,
                                   lowThreshold: bikeLowThreshold, palette: palette)
                }
                if bikeAvailabilityFailed {
                    HStack(spacing: 8) {
                        Text("站點已載入，車數暫時無法取得")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                        Button("重試車數") {
                            Task { await loadNearbyBikes() }
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(palette.accent)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
            }
        }
    }

    // MARK: 營運通告

    private var alertsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "營運通告", systemImage: "megaphone.fill", palette: palette)
            if !alertsLoaded {
                loadingCard("確認營運狀況中…")
            } else if alertsFailed && busAlerts.isEmpty && metroAlerts.isEmpty {
                RetryErrorCard(message: "營運通告暫時無法取得。", palette: palette) {
                    Task { await loadAlerts() }
                }
            } else if busAlerts.isEmpty && metroAlerts.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color(hex: 0x16A34A))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("目前營運正常")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(palette.primaryText)
                        Text("公車與捷運沒有生效中的營運通告")
                            .font(.footnote)
                            .foregroundStyle(palette.secondaryText)
                    }
                    Spacer()
                }
                .padding(16)
                .glassCard(palette, cornerRadius: 20)
                if metroAlertsFailed {
                    Text("捷運通告暫時無法取得（公車通告正常）")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
            } else {
                let alerts = homeAlerts
                let visible = alertsExpanded ? alerts : Array(alerts.prefix(3))
                ForEach(visible) { alert in
                    alertCard(alert)
                }
                if alerts.count > 3 {
                    Button {
                        withAnimation { alertsExpanded.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Text(alertsExpanded ? "收合通告"
                                 : "查看全部通告（共 \(alerts.count) 則）")
                            Image(systemName: alertsExpanded
                                  ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.bold))
                        }
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .cardSurface(palette, cornerRadius: 16)
                }
                if metroAlertsFailed {
                    Text("捷運通告暫時無法取得（公車通告正常）")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
            }
        }
    }

    /// 首頁通告合併清單：標題與內文重複時只留標題，避免同一句話顯示兩次
    private struct HomeAlert: Identifiable {
        var id: String
        var systemImage: String
        var title: String
        var message: String
    }

    private var homeAlerts: [HomeAlert] {
        var result: [HomeAlert] = []
        for alert in metroAlerts {
            let title = alert.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = alert.description.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(HomeAlert(id: "metro|" + alert.id, systemImage: "tram.fill",
                                    title: title.isEmpty ? "捷運營運通告" : title,
                                    message: message == title ? "" : message))
        }
        for alert in busAlerts {
            let title = (alert.Title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (alert.Description ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(HomeAlert(id: "bus|" + alert.id + title,
                                    systemImage: "bus.fill",
                                    title: title.isEmpty ? "公車營運通告" : title,
                                    message: message == title ? "" : message))
        }
        return result
    }

    /// 通告卡：中性卡片色跟其他區塊一致，不用橘色大面積
    private func alertCard(_ alert: HomeAlert) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: alert.systemImage)
                .font(.body.weight(.bold))
                .foregroundStyle(palette.accent)
                .frame(width: 38, height: 38)
                .background(palette.accentSoft)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(alert.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if !alert.message.isEmpty {
                    Text(alert.message)
                        .font(.footnote)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(palette, cornerRadius: 16)
    }

    private func loadingCard(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView().tint(palette.accent)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
            Spacer()
        }
        .padding(18)
        .glassCard(palette, cornerRadius: 20)
    }

    private func distanceText(_ meters: Double) -> String {
        meters < 1000 ? "\(Int(meters.rounded())) 公尺"
                      : String(format: "%.1f 公里", meters / 1000)
    }

    // MARK: 載入（即時資料每次打 API）

    private func loadAll() async {
        // 順序：通勤 ETA → 附近（YouBike 先於捷運）→ 通告最後，
        // 避免首次啟動一堆請求同時撞 TDX 限流、YouBike 先失敗
        await loadPinETA()
        await loadNearby()
        await loadAlerts()
    }

    private func loadPinETA() async {
        var groups: [String: [CommutePin]] = [:]
        for pin in store.pins {
            groups["\(pin.cityRaw)|\(pin.routeName)", default: []].append(pin)
        }
        for pins in groups.values {
            guard let first = pins.first else { continue }
            do {
                let entries = try await APIClient.shared.eta(
                    routeName: first.routeName, city: first.city)
                for pin in pins {
                    let match = entries.first {
                        ($0.Direction ?? 0) == pin.direction
                            && (($0.StopUID != nil && $0.StopUID == pin.stopUID)
                                || ($0.StopID != nil && $0.StopID == pin.stopID)
                                || $0.StopName?.text == pin.stopName)
                    }
                    pinETA[pin.id] = match?.displayText(mode: etaMode) ?? "—"
                    pinArrival[pin.id] = match?.arrivalDate
                }
            } catch {
                for pin in pins where pinETA[pin.id] == nil {
                    pinETA[pin.id] = "讀取失敗"
                }
            }
        }
        lastUpdated = Date()
    }

    private func loadNearby() async {
        guard locationManager.location != nil else { return }
        // YouBike 先載（spatial 小查詢），再載捷運，請求錯開避免撞限流
        if showBike { await loadNearbyBikes() }
        if showMetro { await loadNearbyMetro() }
        lastUpdated = Date()
    }

    private func loadNearbyBikes() async {
        guard let location = locationManager.location else { return }
        let load = await TransitAPI.shared.nearbyBikes(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            radiusMeters: nearbyRadius * 2, limit: 3)
        if load.stationFetchFailed {
            if nearbyBikes.isEmpty {
                bikeError = "附近 YouBike 載入失敗（資料來源忙碌）。"
            }
            return
        }
        nearbyBikes = load.items
        bikeAvailabilityFailed = load.availabilityFailed
        bikeError = nil
        lastUpdated = Date()
    }

    private func loadNearbyMetro() async {
        guard let location = locationManager.location else { return }
        let latitude = location.coordinate.latitude
        let longitude = location.coordinate.longitude
        do {
            let result = try await TransitAPI.shared.metroStations()
            let nearby = TransitAPI.nearby(result.items, latitude: latitude,
                                           longitude: longitude,
                                           radiusMeters: 5000, limit: 1) { $0.coordinate }
            if let first = nearby.first {
                nearestMetro = (station: first.item, distance: first.distance)
                let sameName = result.items.filter { $0.name == first.item.name }
                metroGroup = MetroStationGroup(name: first.item.name,
                                               stations: sameName)
                let trains = try await TransitAPI.shared.nextTrains(
                    system: first.item.system, stationID: first.item.stationID,
                    countPerDirection: 1)
                // 每方向一班，依等待時間排序
                metroNext = trains.sorted {
                    ($0.waitMinutes ?? Int.max) < ($1.waitMinutes ?? Int.max)
                }
                metroError = nil
            }
        } catch {
            if nearestMetro == nil {
                metroError = (error as? LocalizedError)?.errorDescription
                    ?? "附近捷運查詢失敗，請稍後再試"
            }
        }
    }

    private func loadAlerts() async {
        // 雙市循序查、一邊成功先顯示（低優先），最後才查捷運通告，
        // 不跟其他即時請求同時爆打
        var collected: [AlertEntry] = []
        var anySuccess = false
        for city in City.allCases {
            if let entries = try? await APIClient.shared.alerts(city: city) {
                anySuccess = true
                collected += entries
                var seen = Set<String>()
                busAlerts = collected
                    .filter { $0.isActiveNow }
                    .filter { seen.insert($0.id + ($0.Title ?? "")).inserted }
                alertsFailed = false
                alertsLoaded = true
            }
        }
        if let alerts = try? await TransitAPI.shared.metroAlerts() {
            metroAlerts = alerts
            metroAlertsFailed = false
        } else {
            // 捷運通告失敗不擋公車通告；畫面小字標示（線上 Worker Alert 端點目前 404）
            metroAlertsFailed = true
        }
        alertsFailed = !anySuccess
        alertsLoaded = true
    }
}

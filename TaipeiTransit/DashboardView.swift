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
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 15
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
    @State private var nearbyBikes: [(station: BikeStation, distance: Double,
                                      availability: BikeAvailability?)] = []
    @State private var bikeError: String?
    @State private var busAlerts: [AlertEntry] = []
    @State private var metroAlerts: [MetroAlert] = []
    @State private var alertsLoaded = false
    @State private var alertsFailed = false
    @State private var metroAlertsFailed = false
    @State private var liveActivityMessage: String?
    @State private var lastUpdated: Date?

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
                          initialDirection: destination.initialDirection)
            }
            .navigationDestination(for: MetroStationGroup.self) { group in
                MetroStationView(group: group)
            }
            .navigationDestination(for: BikeStation.self) { station in
                BikeStationView(station: station)
            }
            .refreshable { await loadAll() }
            .task {
                locationManager.requestIfNeeded()
                await loadAll()
            }
            .task(id: locationKey) {
                if locationManager.location != nil {
                    await loadNearby()
                }
            }
            .task(id: refreshInterval) {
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
                ForEach(nearbyBikes, id: \.station.id) { item in
                    BikeStationRow(station: item.station, distance: item.distance,
                                   availability: item.availability,
                                   lowThreshold: bikeLowThreshold, palette: palette)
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
                ForEach(metroAlerts) { alert in
                    WarningCard(systemImage: "tram.fill", title: alert.title,
                                message: alert.description, palette: palette)
                }
                ForEach(busAlerts) { alert in
                    WarningCard(systemImage: "bus.fill",
                                title: alert.Title ?? "公車營運通告",
                                message: alert.Description ?? "", palette: palette)
                }
            }
        }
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
        guard let location = locationManager.location else { return }
        let latitude = location.coordinate.latitude
        let longitude = location.coordinate.longitude

        // 附近捷運：站名清單本機算距離，下一班即時打 API
        if showMetro {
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

        // 附近 YouBike：清單本機算距離，車數即時打 API
        if showBike {
            do {
                var found: [(station: BikeStation, distance: Double)] = []
                for city in City.allCases {
                    let result = try await TransitAPI.shared.bikeStations(city: city)
                    found += TransitAPI.nearby(result.items, latitude: latitude,
                                               longitude: longitude,
                                               radiusMeters: nearbyRadius * 2,
                                               limit: 6) { $0.coordinate }
                        .map { (station: $0.item, distance: $0.distance) }
                }
                found = Array(found.sorted { $0.distance < $1.distance }.prefix(3))
                var availabilityByCity: [String: [String: BikeAvailability]] = [:]
                for city in City.allCases {
                    let uids = found.filter { $0.station.cityRaw == city.rawValue }
                        .map { $0.station.stationUID }
                    if !uids.isEmpty {
                        availabilityByCity[city.rawValue] =
                            try await TransitAPI.shared.bikeAvailability(city: city, uids: uids)
                    }
                }
                nearbyBikes = found.map { item in
                    (station: item.station, distance: item.distance,
                     availability: availabilityByCity[item.station.cityRaw]?[item.station.stationUID])
                }
                bikeError = nil
            } catch {
                if nearbyBikes.isEmpty {
                    bikeError = "附近 YouBike 載入失敗（資料來源忙碌）。"
                }
            }
        }
        lastUpdated = Date()
    }

    private func loadAlerts() async {
        var failed = false
        async let taipei = APIClient.shared.alerts(city: .taipei)
        async let newTaipei = APIClient.shared.alerts(city: .newTaipei)
        let taipeiResult = try? await taipei
        let newTaipeiResult = try? await newTaipei
        if taipeiResult == nil && newTaipeiResult == nil {
            failed = true
        } else {
            var seen = Set<String>()
            busAlerts = ((taipeiResult ?? []) + (newTaipeiResult ?? []))
                .filter { $0.isActiveNow }
                .filter { seen.insert($0.id + ($0.Title ?? "")).inserted }
        }
        if let alerts = try? await TransitAPI.shared.metroAlerts() {
            metroAlerts = alerts
            metroAlertsFailed = false
        } else {
            // 捷運通告失敗不擋公車通告；畫面小字標示（線上 Worker Alert 端點目前 404）
            metroAlertsFailed = true
        }
        alertsFailed = failed
        alertsLoaded = true
    }
}

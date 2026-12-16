import SwiftUI
import CoreLocation
import MapKit

// MARK: - YouBike 站列（捷運站頁／首頁／YouBike 分頁共用）

struct BikeStationRow: View {
    let station: BikeStation
    var distance: Double? = nil
    let availability: BikeAvailability?
    /// 站點已載入但車數抓取失敗（顯示 --，與「載入中」分開）
    var availabilityFailed: Bool = false
    let lowThreshold: Int
    let palette: Palette

    var body: some View {
        NavigationLink(value: station) {
            HStack(spacing: 13) {
                Image(systemName: "bicycle")
                    .font(.body.weight(.bold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 44, height: 44)
                    .background(palette.accentSoft)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(station.name)
                        .font(.body.weight(.bold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        CityTag(city: station.city, palette: palette)
                        if let distance {
                            Text(distanceText(distance))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.secondaryText)
                        }
                        if let availability {
                            Text(availability.statusText(lowThreshold: lowThreshold))
                                .font(.caption.weight(.bold))
                                .foregroundStyle(availability.isWarning(lowThreshold: lowThreshold)
                                                 ? palette.warning : Color(hex: 0x16A34A))
                        }
                    }
                }
                Spacer(minLength: 4)
                if let availability {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("可借 \(availability.rentBikes ?? 0)")
                            .font(.subheadline.weight(.heavy))
                            .foregroundStyle((availability.rentBikes ?? 0) <= lowThreshold
                                             ? palette.warning : palette.primaryText)
                        Text("可還 \(availability.returnBikes ?? 0)"
                             + ((availability.electricBikes ?? 0) > 0
                                ? " · 電輔 \(availability.electricBikes ?? 0)" : ""))
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                } else if availabilityFailed {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("--")
                            .font(.subheadline.weight(.heavy))
                            .foregroundStyle(palette.secondaryText)
                        Text("車數暫時無法取得")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                } else {
                    Text("車數載入中")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.secondaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardSurface(palette, cornerRadius: 18)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        guard let availability else { return station.name }
        return "\(station.name)，可借 \(availability.rentBikes ?? 0) 輛，可還 \(availability.returnBikes ?? 0) 位，\(availability.statusText(lowThreshold: lowThreshold))"
    }

    private func distanceText(_ meters: Double) -> String {
        meters < 1000 ? "\(Int(meters.rounded())) 公尺"
                      : String(format: "%.1f 公里", meters / 1000)
    }
}

// MARK: - YouBike 分頁（地圖 + 列表，比照台北公車 App 的 YouBike 功能）

private enum BikeCountMode: String, CaseIterable, Identifiable {
    case rent
    case returnBikes
    var id: String { rawValue }
    var title: String { self == .rent ? "可借數量" : "可停格位" }
    var shortTitle: String { self == .rent ? "可借" : "可還" }
}

struct BikeHomeView: View {
    @Environment(\.activeTab) private var activeTab
    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore
    @EnvironmentObject private var locationManager: LocationManager
    @Environment(\.openURL) private var openURL
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.nearbyRadiusMeters) private var nearbyRadius = 500
    @AppStorage(SettingsKeys.bikeLowThreshold) private var bikeLowThreshold = 2

    @State private var keyword = ""
    @State private var displayedKeyword = ""
    // 全量站名清單只在搜尋時才抓（附近改 spatial 小查詢，不下載全量）
    @State private var allStations: [BikeStation] = []
    @State private var isStaleList = false
    @State private var isSearchLoading = false
    @State private var searchError: String?
    @State private var availability: [String: BikeAvailability] = [:]

    @State private var nearbyItems: [NearbyBikeItem] = []
    @State private var isNearbyLoading = true
    @State private var nearbyInFlight = false
    @State private var nearbyStationFailed = false
    @State private var nearbyAvailabilityFailed = false
    @State private var countMode: BikeCountMode = .rent
    @State private var camera: MapCameraPosition = .automatic
    @State private var selectedStation: BikeStation?
    @State private var hasLoadedOnce = false

    private var isSearching: Bool {
        !displayedKeyword.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var searchResults: [BikeStation] {
        Array(TransitAPI.searchBike(allStations, keyword: displayedKeyword).prefix(30))
    }

    /// 地圖/附近查詢半徑：用設定值，但至少 1000 公尺才找得到站
    private var queryRadius: Int { max(nearbyRadius, 1000) }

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
                    searchCard
                    if isSearching {
                        resultsSection
                    } else {
                        mapSection
                        nearbyListSection
                        favoritesSection
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .background(AmbientBackground(palette: palette))
            .scrollDismissesKeyboard(.interactively)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: BikeStation.self) { station in
                BikeStationView(station: station)
            }
            .navigationDestination(item: $selectedStation) { station in
                BikeStationView(station: station)
            }
            .navigationDestination(for: MetroStationGroup.self) { group in
                MetroStationView(group: group)
            }
            .refreshable {
                if isSearching { await loadSearchList(force: true) }
                await loadNearby()
                await refreshAvailability()
            }
            .task(id: "\(activeTab == .bike)-\(refreshInterval)") {
                // 只有 YouBike 分頁被選取時才載入/自動刷新；切回來立即更新一次
                guard activeTab == .bike else { return }
                locationManager.requestIfNeeded()
                if !hasLoadedOnce {
                    hasLoadedOnce = true
                    centerMapOnUser()
                }
                await loadNearby()
                await refreshAvailability()
                await refreshLoop(intervalSeconds: refreshInterval) {
                    await loadNearby()
                    await refreshAvailability()
                }
            }
            .task(id: keyword) {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                displayedKeyword = keyword
                if isSearching {
                    await loadSearchList()
                    await refreshAvailability()
                }
            }
            .task(id: locationKey) {
                if activeTab == .bike, locationManager.location != nil {
                    centerMapOnUser()
                    await loadNearby()
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("YouBike")
                .font(.title.weight(.heavy))
                .foregroundStyle(palette.primaryText)
            Text("雙北站點即時可借／可還車數")
                .font(.footnote)
                .foregroundStyle(palette.secondaryText)
        }
        .padding(.top, 6)
    }

    private var searchCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.bold))
                .foregroundStyle(palette.accent)
                .frame(width: 38, height: 38)
                .background(palette.accentSoft)
                .clipShape(Circle())
            TextField("搜尋站名或地址，如 板橋、忠孝", text: $keyword)
                .font(.body)
                .foregroundStyle(palette.primaryText)
                .submitLabel(.search)
                .autocorrectionDisabled()
            if !keyword.isEmpty {
                Button {
                    keyword = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜尋")
            }
        }
        .padding(8)
        .cardSurface(palette, cornerRadius: 24, elevated: true)
    }

    // MARK: 地圖（站點圓形數字標記 + 可借/可停切換）

    private var mapSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "附近站點地圖", systemImage: "map.fill",
                          trailing: nearbyItems.isEmpty ? nil
                              : "\(nearbyItems.count) 站 · 即時車數",
                          palette: palette)
            if locationManager.isDenied {
                LocationPromptCard(
                    message: "允許定位後，地圖會顯示你附近的 YouBike 站與即時車數。",
                    palette: palette) {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
            } else if locationManager.location == nil {
                loadingCard("定位中…")
            } else {
                ZStack(alignment: .top) {
                    Map(position: $camera) {
                        UserAnnotation()
                        ForEach(nearbyItems) { item in
                            if let coordinate = item.station.coordinate {
                                Annotation(item.station.name, coordinate: coordinate) {
                                    Button {
                                        selectedStation = item.station
                                    } label: {
                                        mapMarker(item)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(markerAccessibility(item))
                                }
                                .annotationTitles(.hidden)
                            }
                        }
                    }
                    .mapStyle(.standard(elevation: .flat,
                                        pointsOfInterest: .excludingAll,
                                        showsTraffic: false))
                    .frame(height: 340)

                    Picker("顯示數量", selection: $countMode) {
                        ForEach(BikeCountMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(6)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 14,
                                                     style: .continuous))
                    .padding(12)

                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button {
                                centerMapOnUser()
                            } label: {
                                Image(systemName: "location.fill")
                                    .font(.body.weight(.bold))
                                    .foregroundStyle(palette.accent)
                                    .frame(width: 44, height: 44)
                                    .background(.regularMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("回到我的位置")
                        }
                    }
                    .padding(12)
                }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
                if isNearbyLoading && nearbyItems.isEmpty {
                    loadingCard("載入附近站點中…")
                }
            }
        }
    }

    private func countValue(_ item: NearbyBikeItem) -> Int? {
        guard let availability = item.availability else { return nil }
        return countMode == .rent ? availability.rentBikes
                                  : availability.returnBikes
    }

    private func markerColor(_ item: NearbyBikeItem) -> Color {
        guard let value = countValue(item) else { return Color(hex: 0x6B7280) }
        if value == 0 { return Color(hex: 0x6B7280) }
        if value <= bikeLowThreshold { return palette.warning }
        return palette.accentDeep
    }

    private func mapMarker(_ item: NearbyBikeItem) -> some View {
        ZStack(alignment: .topTrailing) {
            Text(countValue(item).map { "\($0)" } ?? "--")
                .font(.system(size: 11, weight: .heavy))
                .foregroundStyle(.white)
                .frame(width: 23, height: 23)
                .background(markerColor(item))
                .clipShape(Circle())
                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                .shadow(color: .black.opacity(0.25), radius: 2, x: 0, y: 1)
            if (item.availability?.electricBikes ?? 0) > 0 {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 6, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(width: 11, height: 11)
                    .background(Color(hex: 0xD97706))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(.white, lineWidth: 1))
                    .offset(x: 4, y: -4)
            }
        }
    }

    private func markerAccessibility(_ item: NearbyBikeItem) -> String {
        guard let availability = item.availability else {
            return "\(item.station.name)，車數暫時無法取得"
        }
        return "\(item.station.name)，可借 \(availability.rentBikes ?? 0) 輛，"
            + "可還 \(availability.returnBikes ?? 0) 位"
            + ((availability.electricBikes ?? 0) > 0
               ? "，電輔車 \(availability.electricBikes ?? 0) 輛" : "")
    }

    private func centerMapOnUser() {
        guard let location = locationManager.location else { return }
        let span = max(Double(queryRadius) * 2.6 / 111_000, 0.012)
        camera = .region(MKCoordinateRegion(
            center: location.coordinate,
            span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span)))
    }

    // MARK: 附近列表（依距離排序，右側數字跟著可借/可停切換）

    private var nearbyListSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "附近站點", systemImage: "location.fill",
                          trailing: nearbyItems.isEmpty ? nil : "依距離排序",
                          palette: palette)
            if locationManager.isDenied {
                EmptyHintCard(systemImage: "location.slash",
                              title: "定位未開啟",
                              message: "開啟定位後顯示附近站點；也可以直接搜尋站名。",
                              palette: palette)
            } else if nearbyStationFailed && nearbyItems.isEmpty {
                RetryErrorCard(message: "附近 YouBike 載入失敗（資料來源忙碌）。",
                               palette: palette) {
                    Task { await loadNearby() }
                }
            } else if isNearbyLoading && nearbyItems.isEmpty {
                loadingCard(locationManager.location == nil
                            ? "定位中…" : "尋找附近站點中…")
            } else if nearbyItems.isEmpty {
                EmptyHintCard(systemImage: "bicycle",
                              title: "附近查無 YouBike 站",
                              message: "你可能不在雙北範圍內，先用搜尋找站點吧。",
                              palette: palette)
            } else {
                ForEach(Array(nearbyItems.prefix(20))) { item in
                    bikeListRow(item)
                }
                if nearbyAvailabilityFailed {
                    HStack(spacing: 8) {
                        Text("站點已載入，車數暫時無法取得")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                        Button("重試車數") {
                            Task { await loadNearby() }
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

    private func bikeListRow(_ item: NearbyBikeItem) -> some View {
        NavigationLink(value: item.station) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(item.station.name)
                            .font(.body.weight(.bold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                        if (item.availability?.electricBikes ?? 0) > 0 {
                            Image(systemName: "bolt.fill")
                                .font(.caption.weight(.heavy))
                                .foregroundStyle(Color(hex: 0xD97706))
                                .accessibilityLabel("有電輔車")
                        }
                    }
                    HStack(spacing: 6) {
                        CityTag(city: item.station.city, palette: palette)
                        Text(distanceText(item.distance))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.secondaryText)
                        if let time = updateTimeText(item.availability) {
                            Text("資料 \(time)")
                                .font(.caption)
                                .foregroundStyle(palette.secondaryText)
                        }
                        if let availability = item.availability {
                            Text(availability.statusText(lowThreshold: bikeLowThreshold))
                                .font(.caption.weight(.bold))
                                .foregroundStyle(
                                    availability.isWarning(lowThreshold: bikeLowThreshold)
                                        ? palette.warning : Color(hex: 0x16A34A))
                        }
                    }
                }
                Spacer(minLength: 4)
                VStack(spacing: 2) {
                    Text(countValue(item).map { "\($0)" } ?? "--")
                        .font(.subheadline.weight(.heavy))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(markerColor(item))
                        .clipShape(Circle())
                    Text(countMode.shortTitle)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                }
                if let availability = item.availability {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(countMode == .rent
                             ? "可還 \(availability.returnBikes ?? 0)"
                             : "可借 \(availability.rentBikes ?? 0)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.secondaryText)
                        if (availability.electricBikes ?? 0) > 0 {
                            Text("電輔 \(availability.electricBikes ?? 0)")
                                .font(.caption)
                                .foregroundStyle(palette.secondaryText)
                        }
                    }
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.secondaryText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardSurface(palette, cornerRadius: 18)
        .accessibilityLabel(markerAccessibility(item))
    }

    private func distanceText(_ meters: Double) -> String {
        meters < 1000 ? "\(Int(meters.rounded())) 公尺"
                      : String(format: "%.1f 公里", meters / 1000)
    }

    private func updateTimeText(_ availability: BikeAvailability?) -> String? {
        guard let raw = availability?.updateTime, raw.count >= 16 else { return nil }
        return String(raw.dropFirst(11).prefix(5))
    }

    // MARK: 搜尋（這時才抓全量清單本機比對）

    private var resultsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "搜尋結果", systemImage: "magnifyingglass",
                          trailing: isSearchLoading ? "載入站名中…"
                              : "\(searchResults.count) 站",
                          palette: palette)
            if let searchError {
                RetryErrorCard(message: searchError, palette: palette) {
                    Task {
                        await loadSearchList(force: true)
                        await refreshAvailability()
                    }
                }
            }
            if isStaleList {
                Text("站名清單更新失敗，先用上次的清單搜尋；車數仍即時抓取。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
            if isSearchLoading && allStations.isEmpty {
                loadingCard("載入 YouBike 站名清單中…")
            } else if searchResults.isEmpty && !isSearchLoading {
                EmptyHintCard(systemImage: "bicycle",
                              title: "找不到符合的 YouBike 站",
                              message: "確認一下站名，或試試附近的地標名稱。",
                              palette: palette)
            } else {
                ForEach(searchResults) { station in
                    BikeStationRow(station: station,
                                   availability: availability[station.id],
                                   lowThreshold: bikeLowThreshold, palette: palette)
                }
            }
        }
    }

    private var favoritesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "收藏站點", systemImage: "star.fill", palette: palette)
            if store.bikeFavorites.isEmpty {
                EmptyHintCard(systemImage: "star",
                              title: "還沒有收藏站點",
                              message: "進站點頁點星號，就能把常用站放在這裡看車數。",
                              palette: palette)
            } else {
                ForEach(store.bikeFavorites) { favorite in
                    let station = allStations.first(where: {
                        $0.cityRaw == favorite.cityRaw
                            && $0.stationUID == favorite.stationUID
                    }) ?? favorite.station
                    BikeStationRow(station: station,
                                   availability: availability[station.id],
                                   lowThreshold: bikeLowThreshold, palette: palette)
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
        .cardSurface(palette)
    }

    // MARK: 載入

    /// 附近站點 + 車數：spatial 小查詢（地圖最多 30 站、最近優先），
    /// 站點先顯示、車數每批 8 站逐批補上數字，部分成功不整段失敗
    private func loadNearby() async {
        guard let location = locationManager.location, !nearbyInFlight else { return }
        nearbyInFlight = true
        defer { nearbyInFlight = false }
        if nearbyItems.isEmpty { isNearbyLoading = true }

        var load = await TransitAPI.shared.nearbyBikes(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            radiusMeters: queryRadius, limit: 30) { partial in
            if !partial.items.isEmpty {
                nearbyItems = partial.items
                nearbyStationFailed = false
                isNearbyLoading = false
            }
        }
        // 半徑內沒站就擴大到 2 公里再找一次
        if !load.stationFetchFailed && load.items.isEmpty && queryRadius < 2000 {
            load = await TransitAPI.shared.nearbyBikes(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                radiusMeters: 2000, limit: 30) { partial in
                if !partial.items.isEmpty {
                    nearbyItems = partial.items
                    nearbyStationFailed = false
                    isNearbyLoading = false
                }
            }
        }
        if load.stationFetchFailed {
            if nearbyItems.isEmpty { nearbyStationFailed = true }
        } else {
            nearbyItems = load.items
            nearbyStationFailed = false
            nearbyAvailabilityFailed = load.availabilityFailed
        }
        isNearbyLoading = false
    }

    /// 全量站名清單：只在搜尋時抓，循序雙市節制請求；單市失敗不擋另一市
    private func loadSearchList(force: Bool = false) async {
        if !force && !allStations.isEmpty { return }
        isSearchLoading = true
        var fetched: [BikeStation] = []
        var stale = false
        var hadSuccess = false
        for city in City.allCases {
            do {
                let result = try await TransitAPI.shared.bikeStations(
                    city: city, forceRefresh: force)
                fetched += result.items
                stale = stale || result.isStale
                hadSuccess = true
            } catch {
                continue
            }
        }
        if hadSuccess && !fetched.isEmpty {
            allStations = fetched
            isStaleList = stale
            searchError = nil
        } else if allStations.isEmpty {
            searchError = "YouBike 站名載入失敗（資料來源忙碌），請稍後再試。"
        }
        isSearchLoading = false
    }

    /// 搜尋結果 + 收藏的車數即時抓取（附近車數由 loadNearby 處理，45 秒快取防重複打）
    private func refreshAvailability() async {
        var wanted: [BikeStation] = []
        wanted += searchResults.prefix(12)
        wanted += store.bikeFavorites.map { $0.station }
        var seen = Set<String>()
        wanted = wanted.filter { seen.insert($0.id).inserted }
        for city in City.allCases {
            let uids = wanted.filter { $0.cityRaw == city.rawValue }
                .map { $0.stationUID }
            guard !uids.isEmpty else { continue }
            if let result = try? await TransitAPI.shared.bikeAvailability(
                city: city, uids: uids, onPartial: { partial in
                    for (uid, value) in partial {
                        availability["\(city.rawValue)|\(uid)"] = value
                    }
                }) {
                for (uid, value) in result {
                    availability["\(city.rawValue)|\(uid)"] = value
                }
            }
        }
    }
}

// MARK: - YouBike 站點詳情

struct BikeStationView: View {
    let station: BikeStation

    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.bikeLowThreshold) private var bikeLowThreshold = 2

    @State private var availability: BikeAvailability?
    @State private var nearestMetro: [(station: MetroStation, distance: Double)] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var lastUpdated: Date?
    @State private var isVisible = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerCard
                countsCard
                nearestMetroSection
                if let lastUpdated {
                    Text("更新 \(lastUpdated.formatted(date: .omitted, time: .standard))"
                         + (refreshInterval > 0 ? " · 每 \(refreshInterval) 秒自動更新" : " · 自動更新已關閉"))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
        .background(AmbientBackground(palette: palette))
        .navigationTitle(station.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await loadAvailability() }
        .task {
            await loadAvailability()
            await loadNearestMetro()
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task(id: "\(isVisible)-\(refreshInterval)") {
            guard isVisible else { return }
            if availability != nil { await loadAvailability() }
            await refreshLoop(intervalSeconds: refreshInterval) {
                await loadAvailability()
            }
        }
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "bicycle")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(palette.accentDeep)
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(station.name)
                    .font(.title3.weight(.heavy))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(2)
                Text("\(station.city.displayName)"
                     + (station.address.map { " · \($0)" } ?? "")
                     + (station.capacity.map { " · 總柱位 \($0)" } ?? ""))
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            favoriteButton
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(palette, cornerRadius: 20, elevated: true)
    }

    private var favoriteButton: some View {
        let isFavorite = store.isBikeFavorite(cityRaw: station.cityRaw,
                                              stationUID: station.stationUID)
        return Button {
            store.toggleBikeFavorite(BikeFavorite(cityRaw: station.cityRaw,
                                                  stationUID: station.stationUID,
                                                  name: station.name,
                                                  address: station.address,
                                                  capacity: station.capacity,
                                                  latitude: station.latitude,
                                                  longitude: station.longitude))
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.body.weight(.semibold))
                .foregroundStyle(isFavorite ? Color(hex: 0xD97706) : palette.secondaryText)
                .frame(width: 44, height: 44)
                .background(palette.chip.opacity(0.6))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFavorite ? "取消收藏 \(station.name)" : "收藏 \(station.name)")
    }

    private var countsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "即時車數", systemImage: "bicycle", palette: palette)
            if let errorMessage {
                RetryErrorCard(message: errorMessage, palette: palette) {
                    Task { await loadAvailability() }
                }
            } else if isLoading && availability == nil {
                HStack(spacing: 12) {
                    ProgressView().tint(palette.accent)
                    Text("查詢車數中…")
                        .font(.subheadline)
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                }
                .padding(18)
                .cardSurface(palette)
            } else if let availability {
                HStack(spacing: 12) {
                    countTile(title: "可借", value: availability.rentBikes ?? 0,
                              warning: (availability.rentBikes ?? 0) <= bikeLowThreshold)
                    countTile(title: "可還", value: availability.returnBikes ?? 0,
                              warning: (availability.returnBikes ?? 0) <= bikeLowThreshold)
                    countTile(title: "電輔車", value: availability.electricBikes ?? 0,
                              warning: false)
                }
                HStack(spacing: 8) {
                    Text(availability.statusText(lowThreshold: bikeLowThreshold))
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(availability.isWarning(lowThreshold: bikeLowThreshold)
                                         ? palette.warning : Color(hex: 0x16A34A))
                    if let general = availability.generalBikes {
                        Text("一般車 \(general) 輛")
                            .font(.footnote)
                            .foregroundStyle(palette.secondaryText)
                    }
                    Spacer()
                    if let updateTime = availability.updateTime {
                        Text("資料時間 \(String(updateTime.prefix(16)).replacingOccurrences(of: "T", with: " "))")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                }
                .padding(.horizontal, 4)
            } else {
                EmptyHintCard(systemImage: "bicycle",
                              title: "目前無即時車數",
                              message: "此站可能暫停營運或資料暫時無法取得。",
                              palette: palette)
            }
        }
    }

    private func countTile(title: String, value: Int, warning: Bool) -> some View {
        VStack(spacing: 4) {
            Text("\(value)")
                .font(.title.weight(.heavy))
                .foregroundStyle(warning ? palette.warning : palette.primaryText)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .cardSurface(palette, cornerRadius: 18)
    }

    private var nearestMetroSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "最近捷運站", systemImage: "tram.fill", palette: palette)
            if nearestMetro.isEmpty {
                EmptyHintCard(systemImage: "tram",
                              title: "查無附近捷運站資料",
                              message: "站名清單載入後會自動顯示最近的捷運站。",
                              palette: palette)
            } else {
                ForEach(nearestMetro, id: \.station.id) { item in
                    NavigationLink(value: MetroStationGroup(name: item.station.name,
                                                            stations: [item.station])) {
                        HStack(spacing: 12) {
                            Image(systemName: "tram.fill")
                                .font(.body.weight(.bold))
                                .foregroundStyle(palette.accent)
                                .frame(width: 44, height: 44)
                                .background(palette.accentSoft)
                                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(item.station.name)站")
                                    .font(.body.weight(.bold))
                                    .foregroundStyle(palette.primaryText)
                                Text("\(item.station.system.shortName) \(item.station.stationID)")
                                    .font(.caption)
                                    .foregroundStyle(palette.secondaryText)
                            }
                            Spacer()
                            Text(item.distance < 1000
                                 ? "\(Int(item.distance.rounded())) 公尺"
                                 : String(format: "%.1f 公里", item.distance / 1000))
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(palette.accent)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.secondaryText)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .cardSurface(palette, cornerRadius: 18)
                }
            }
        }
    }

    private func loadAvailability() async {
        do {
            let result = try await TransitAPI.shared.bikeAvailability(
                city: station.city, uids: [station.stationUID])
            availability = result[station.stationUID]
            errorMessage = nil
            lastUpdated = Date()
        } catch {
            if availability == nil {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? "車數查詢失敗，請稍後再試"
            }
        }
        isLoading = false
    }

    private func loadNearestMetro() async {
        guard let coordinate = station.coordinate,
              let result = try? await TransitAPI.shared.metroStations() else { return }
        nearestMetro = TransitAPI.nearby(result.items,
                                         latitude: coordinate.latitude,
                                         longitude: coordinate.longitude,
                                         radiusMeters: 3000, limit: 3) { $0.coordinate }
            .map { (station: $0.item, distance: $0.distance) }
    }
}

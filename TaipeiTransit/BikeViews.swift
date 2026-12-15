import SwiftUI
import CoreLocation

// MARK: - YouBike 站列（捷運站頁／首頁／YouBike 分頁共用）

struct BikeStationRow: View {
    let station: BikeStation
    var distance: Double? = nil
    let availability: BikeAvailability?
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

// MARK: - YouBike 分頁

struct BikeHomeView: View {
    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore
    @EnvironmentObject private var locationManager: LocationManager
    @Environment(\.openURL) private var openURL
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 15
    @AppStorage(SettingsKeys.nearbyRadiusMeters) private var nearbyRadius = 500
    @AppStorage(SettingsKeys.bikeLowThreshold) private var bikeLowThreshold = 2

    @State private var keyword = ""
    @State private var displayedKeyword = ""
    @State private var allStations: [BikeStation] = []
    @State private var isStaleList = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var availability: [String: BikeAvailability] = [:]
    @State private var nearbyExpanded = false

    private var searchResults: [BikeStation] {
        Array(TransitAPI.searchBike(allStations, keyword: displayedKeyword).prefix(30))
    }

    private var nearbyStations: [(station: BikeStation, distance: Double)] {
        guard let location = locationManager.location else { return [] }
        let radius = nearbyExpanded ? nearbyRadius * 2 : nearbyRadius
        return TransitAPI.nearby(allStations,
                                 latitude: location.coordinate.latitude,
                                 longitude: location.coordinate.longitude,
                                 radiusMeters: radius, limit: 10) { $0.coordinate }
            .map { (station: $0.item, distance: $0.distance) }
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
                    searchCard
                    if let errorMessage {
                        RetryErrorCard(message: errorMessage, palette: palette) {
                            Task { await load(force: true) }
                        }
                    }
                    if isStaleList {
                        Text("站名清單更新失敗，先用上次的清單搜尋；車數仍即時抓取。")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                    if !displayedKeyword.trimmingCharacters(in: .whitespaces).isEmpty {
                        resultsSection
                    } else {
                        nearbySection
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
            .navigationDestination(for: MetroStationGroup.self) { group in
                MetroStationView(group: group)
            }
            .refreshable {
                await load(force: true)
                await refreshAvailability()
            }
            .task {
                locationManager.requestIfNeeded()
                await load()
                await refreshAvailability()
            }
            .task(id: keyword) {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                displayedKeyword = keyword
                await refreshAvailability()
            }
            .task(id: locationKey) {
                nearbyExpanded = false
                if !allStations.isEmpty {
                    await refreshAvailability()
                }
            }
            .task(id: refreshInterval) {
                await refreshLoop(intervalSeconds: refreshInterval) {
                    await refreshAvailability()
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

    private var resultsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "搜尋結果", systemImage: "magnifyingglass",
                          trailing: isLoading ? "載入站名中…" : "\(searchResults.count) 站",
                          palette: palette)
            if isLoading && allStations.isEmpty {
                loadingCard("載入 YouBike 站名清單中…")
            } else if searchResults.isEmpty {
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

    private var nearbySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "附近站點", systemImage: "location.fill",
                          trailing: nearbyStations.isEmpty ? nil : "依距離排序",
                          palette: palette)
            if locationManager.isDenied {
                LocationPromptCard(
                    message: "允許定位後，這裡會列出你附近的 YouBike 站與即時車數。",
                    palette: palette) {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
            } else if isLoading && allStations.isEmpty {
                loadingCard("載入附近站點中…")
            } else if locationManager.location == nil {
                loadingCard("定位中…")
            } else if nearbyStations.isEmpty {
                EmptyHintCard(systemImage: "bicycle",
                              title: "附近 \(nearbyRadius * 2) 公尺內沒有站點",
                              message: "你可能不在雙北範圍內，先用搜尋找站點吧。",
                              palette: palette)
            } else {
                ForEach(nearbyStations, id: \.station.id) { item in
                    BikeStationRow(station: item.station, distance: item.distance,
                                   availability: availability[item.station.id],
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
                    if let station = allStations.first(where: {
                        $0.cityRaw == favorite.cityRaw && $0.stationUID == favorite.stationUID
                    }) {
                        BikeStationRow(station: station,
                                       availability: availability[station.id],
                                       lowThreshold: bikeLowThreshold, palette: palette)
                    }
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

    private func load(force: Bool = false) async {
        isLoading = true
        var fetched: [BikeStation] = []
        var stale = false
        var hadSuccess = false
        // 循序抓雙市清單，節制請求避免撞限流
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
            errorMessage = nil
            // 附近半徑內沒站就自動擴大一倍
            if let location = locationManager.location {
                let within = TransitAPI.nearby(
                    fetched, latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    radiusMeters: nearbyRadius, limit: 1) { $0.coordinate }
                nearbyExpanded = within.isEmpty
            }
        } else if allStations.isEmpty {
            errorMessage = "YouBike 站名載入失敗（資料來源忙碌），請稍後再試。"
        }
        isLoading = false
    }

    /// 車數即時抓取：附近 + 收藏 + 搜尋結果（每市一批），不拿舊快取
    private func refreshAvailability() async {
        var wanted: [BikeStation] = []
        wanted += nearbyStations.map { $0.station }
        wanted += searchResults.prefix(12)
        for favorite in store.bikeFavorites {
            if let station = allStations.first(where: {
                $0.cityRaw == favorite.cityRaw && $0.stationUID == favorite.stationUID
            }) {
                wanted.append(station)
            }
        }
        var seen = Set<String>()
        wanted = wanted.filter { seen.insert($0.id).inserted }
        for city in City.allCases {
            let uids = wanted.filter { $0.cityRaw == city.rawValue }
                .map { $0.stationUID }
            guard !uids.isEmpty else { continue }
            if let result = try? await TransitAPI.shared.bikeAvailability(
                city: city, uids: uids) {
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
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 15
    @AppStorage(SettingsKeys.bikeLowThreshold) private var bikeLowThreshold = 2

    @State private var availability: BikeAvailability?
    @State private var nearestMetro: [(station: MetroStation, distance: Double)] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var lastUpdated: Date?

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
        .task(id: refreshInterval) {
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
                                                  name: station.name))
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

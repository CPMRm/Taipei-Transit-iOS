import SwiftUI
import CoreLocation

struct MetroLineDestination: Hashable {
    var systemRaw: String
    var lineID: String
    var name: String
    var colorHex: String?
    var system: MetroSystem { MetroSystem(rawValue: systemRaw) ?? .trtc }
}

// MARK: - 捷運分頁

struct MetroHomeView: View {
    @Binding var deepLinkGroup: MetroStationGroup?
    @Environment(\.activeTab) private var activeTab
    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore

    @State private var keyword = ""
    @State private var displayedKeyword = ""
    @State private var stations: [MetroStation] = []
    @State private var lines: [MetroLine] = []
    @State private var isStaleList = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var navigationPath = NavigationPath()

    private var searchResults: [MetroStationGroup] {
        TransitAPI.searchMetro(stations, keyword: displayedKeyword)
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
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
                        Text("站名清單更新失敗，先用上次的清單搜尋；下一班仍即時抓取。")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                    if !displayedKeyword.trimmingCharacters(in: .whitespaces).isEmpty {
                        resultsSection
                    } else {
                        favoritesSection
                        linesSection
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .background(AmbientBackground(palette: palette))
            .scrollDismissesKeyboard(.interactively)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: MetroStationGroup.self) { group in
                MetroStationView(group: group)
            }
            .navigationDestination(for: MetroLineDestination.self) { destination in
                MetroLineStationsView(destination: destination, allStations: stations)
            }
            .navigationDestination(for: BikeStation.self) { station in
                BikeStationView(station: station)
            }
            .refreshable { await load(force: true) }
            .task(id: deepLinkGroup) {
                guard let group = deepLinkGroup else { return }
                try? await Task.sleep(nanoseconds: 150_000_000)
                navigationPath = NavigationPath()
                navigationPath.append(group)
                deepLinkGroup = nil
            }
            .task(id: activeTab == .metro) {
                // 背景分頁不預載站名清單；切到捷運分頁才載（靜態清單有快取）
                guard activeTab == .metro else { return }
                await load()
            }
            .task(id: keyword) {
                // 本機搜尋也要 debounce，避免打字中途閃爍；舊查詢自動取消不蓋新結果
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                displayedKeyword = keyword
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("捷運")
                .font(.title.weight(.heavy))
                .foregroundStyle(palette.primaryText)
            Text("臺北捷運 · 新北捷運，下一班即時查詢")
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
            TextField("搜尋站名，如 板橋、台北車站、西門", text: $keyword)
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
            if isLoading && stations.isEmpty {
                loadingCard("載入捷運站名清單中…")
            } else if searchResults.isEmpty {
                EmptyHintCard(systemImage: "tram",
                              title: "找不到符合的捷運站",
                              message: "確認一下站名，或試試簡稱，例如「板橋」「西門」。",
                              palette: palette)
            } else {
                ForEach(searchResults) { group in
                    stationGroupCard(group)
                }
            }
        }
    }

    private var favoritesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "收藏車站", systemImage: "star.fill", palette: palette)
            if store.metroFavorites.isEmpty {
                EmptyHintCard(systemImage: "star",
                              title: "還沒有收藏車站",
                              message: "進站頁點星號，就能把常用車站放在這裡一鍵看下一班。",
                              palette: palette)
            } else {
                ForEach(store.metroFavorites) { favorite in
                    if let station = stations.first(where: {
                        $0.systemRaw == favorite.systemRaw && $0.stationID == favorite.stationID
                    }) {
                        stationGroupCard(MetroStationGroup(name: station.name,
                                                           stations: [station]))
                    } else {
                        stationGroupCard(MetroStationGroup(
                            name: favorite.name,
                            stations: [MetroStation(systemRaw: favorite.systemRaw,
                                                    stationID: favorite.stationID,
                                                    name: favorite.name, address: nil,
                                                    latitude: nil, longitude: nil)]))
                    }
                }
            }
        }
    }

    private var linesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "路線", systemImage: "tram.fill", palette: palette)
            if isLoading && lines.isEmpty {
                loadingCard("載入路線中…")
            } else if lines.isEmpty {
                EmptyHintCard(systemImage: "tram",
                              title: "路線暫時無法載入",
                              message: "下拉重新整理再試一次，搜尋站名不受影響。",
                              palette: palette)
            } else {
                ForEach(lines) { line in
                    NavigationLink(value: MetroLineDestination(
                        systemRaw: line.systemRaw, lineID: line.lineID,
                        name: line.name, colorHex: line.colorHex)) {
                        HStack(spacing: 12) {
                            Circle()
                                .fill(Color(hexString: line.colorHex))
                                .frame(width: 12, height: 12)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(line.name)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(palette.primaryText)
                                Text(MetroSystem(rawValue: line.systemRaw)?.displayName ?? "")
                                    .font(.caption)
                                    .foregroundStyle(palette.secondaryText)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.secondaryText)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .glassCard(palette, cornerRadius: 18, interactive: true)
                }
            }
        }
    }

    private func stationGroupCard(_ group: MetroStationGroup) -> some View {
        NavigationLink(value: group) {
            HStack(spacing: 13) {
                Image(systemName: "tram.fill")
                    .font(.body.weight(.bold))
                    .foregroundStyle(palette.accent)
                    .frame(width: 44, height: 44)
                    .background(palette.accentSoft)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(group.name)站")
                        .font(.body.weight(.bold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    Text(group.stations.map {
                        "\($0.system.shortName) \($0.stationID)"
                    }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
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
        do {
            let result = try await TransitAPI.shared.metroStations(forceRefresh: force)
            stations = result.items
            isStaleList = result.isStale
            errorMessage = nil
        } catch {
            if stations.isEmpty {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? "捷運站名載入失敗，請稍後再試"
            }
        }
        var fetchedLines: [MetroLine] = []
        for system in MetroSystem.allCases {
            if let systemLines = try? await TransitAPI.shared.metroLines(system: system) {
                fetchedLines += systemLines
            }
        }
        if !fetchedLines.isEmpty {
            lines = fetchedLines
        }
        isLoading = false
    }
}

// MARK: - 路線站列表

struct MetroLineStationsView: View {
    let destination: MetroLineDestination
    let allStations: [MetroStation]

    @Environment(\.palette) private var palette
    @State private var stations: [MetroStation] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color(hexString: destination.colorHex))
                        .frame(width: 12, height: 12)
                    Text("\(destination.system.displayName) · \(stations.count) 站")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                }
                if let errorMessage {
                    RetryErrorCard(message: errorMessage, palette: palette) {
                        Task { await load() }
                    }
                }
                if isLoading && stations.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView().tint(palette.accent)
                        Text("載入站序中…")
                            .font(.subheadline)
                            .foregroundStyle(palette.secondaryText)
                        Spacer()
                    }
                    .padding(18)
                    .cardSurface(palette)
                }
                ForEach(Array(stations.enumerated()), id: \.element.id) { index, station in
                    NavigationLink(value: MetroStationGroup(name: station.name,
                                                            stations: [station])) {
                        HStack(spacing: 12) {
                            Text("\(index + 1)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.secondaryText)
                                .frame(width: 28)
                            Text("\(station.name)站")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(palette.primaryText)
                            Spacer()
                            Text(station.stationID)
                                .font(.caption)
                                .foregroundStyle(palette.secondaryText)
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
                    .cardSurface(palette, cornerRadius: 16)
                }
            }
            .padding(18)
        }
        .background(AmbientBackground(palette: palette))
        .navigationTitle(destination.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        isLoading = true
        do {
            stations = try await TransitAPI.shared.stationsOfLine(
                system: destination.system, lineID: destination.lineID,
                allStations: allStations)
            errorMessage = nil
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? "站序載入失敗，請稍後再試"
        }
        isLoading = false
    }
}

// MARK: - 捷運站頁

struct MetroStationView: View {
    let group: MetroStationGroup

    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.nearbyRadiusMeters) private var nearbyRadius = 500
    @AppStorage(SettingsKeys.metroNextCount) private var metroNextCount = 3
    @AppStorage(SettingsKeys.bikeLowThreshold) private var bikeLowThreshold = 2
    @AppStorage(SettingsKeys.liveActivityEnabled) private var liveActivityEnabled = true

    @State private var selectedStationID: String?
    @State private var lines: [MetroLine] = []
    @State private var nextTrains: [NextTrain] = []
    @State private var firstLastRows: [FirstLastRow] = []
    @State private var nearbyBikes: [NearbyBikeItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var firstLastError: String?
    @State private var bikesError: String?
    @State private var bikesAvailabilityFailed = false
    @State private var liveActivityMessage: String?
    @State private var lastUpdated: Date?
    @State private var isVisible = false

    private var station: MetroStation {
        group.stations.first { $0.id == selectedStationID } ?? group.stations[0]
    }

    private var lineColorMap: [String: String?] {
        Dictionary(uniqueKeysWithValues: lines.map { ($0.lineID, $0.colorHex) })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerCard
                if group.stations.count > 1 {
                    stationPicker
                }
                nextTrainsSection
                firstLastSection
                nearbyBikesSection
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
        .navigationTitle("\(group.name)站")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await loadAll() }
        .task(id: station.id) { await loadAll() }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task(id: "\(station.id)-\(isVisible)-\(refreshInterval)-\(metroNextCount)") {
            // 切走分頁/離開站頁停掉自動刷新；回來立即更新一次
            guard isVisible else { return }
            if !nextTrains.isEmpty { await loadNextTrains() }
            await refreshLoop(intervalSeconds: refreshInterval) {
                await loadNextTrains()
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

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Image(systemName: "tram.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(palette.accentDeep)
                    .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(group.name)站")
                        .font(.title3.weight(.heavy))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    Text("\(station.system.displayName) · \(station.stationID)"
                         + (station.address.map { " · \($0)" } ?? ""))
                        .font(.footnote)
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                favoriteButton
            }
            if !lines.isEmpty {
                HStack(spacing: 8) {
                    ForEach(lines) { line in
                        MetroLineBadge(lineID: line.lineID, lineName: line.name,
                                       colorHex: line.colorHex, palette: palette)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(palette, cornerRadius: 20, elevated: true)
    }

    private var favoriteButton: some View {
        let isFavorite = store.isMetroFavorite(systemRaw: station.systemRaw,
                                               stationID: station.stationID)
        return Button {
            store.toggleMetroFavorite(MetroFavorite(systemRaw: station.systemRaw,
                                                    stationID: station.stationID,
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
        .accessibilityLabel(isFavorite ? "取消收藏 \(station.name)站" : "收藏 \(station.name)站")
    }

    private var stationPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(group.stations) { item in
                    Button {
                        selectedStationID = item.id
                    } label: {
                        Text("\(item.system.shortName) \(item.stationID)")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(station.id == item.id
                                             ? Color.white : palette.primaryText)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 38)
                            .background(station.id == item.id
                                        ? palette.accentDeep : palette.chip)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
        .scrollClipDisabled()
    }

    // MARK: 下一班

    private var directionGroups: [(key: String, trains: [NextTrain])] {
        var order: [String] = []
        var map: [String: [NextTrain]] = [:]
        for train in nextTrains {
            let key = "\(train.lineID)|\(train.destinationName)"
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(train)
        }
        return order.map { (key: $0, trains: map[$0] ?? []) }
    }

    private var nextTrainsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "下一班", systemImage: "clock.fill",
                          trailing: "來源逐項標示", palette: palette)
            if let errorMessage {
                RetryErrorCard(message: errorMessage, palette: palette) {
                    Task { await loadNextTrains() }
                }
            } else if isLoading && nextTrains.isEmpty {
                HStack(spacing: 12) {
                    ProgressView().tint(palette.accent)
                    Text("查詢下一班中…")
                        .font(.subheadline)
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                }
                .padding(18)
                .cardSurface(palette)
            } else if nextTrains.isEmpty {
                EmptyHintCard(systemImage: "tram",
                              title: "目前查無下一班",
                              message: "可能末班已過，或此站無時刻表資料。",
                              palette: palette)
            } else {
                ForEach(directionGroups, id: \.key) { group in
                    directionCard(group.trains)
                }
                Text("捷運沒有開放即時 GPS；進站中來自即時看板，其餘依站別時刻表推導，班距為推估。")
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    private func directionCard(_ trains: [NextTrain]) -> some View {
        let first = trains[0]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(hexString: lineColorMap[first.lineID] ?? nil))
                    .frame(width: 11, height: 11)
                Text(first.destinationName.isEmpty
                     ? (lines.first { $0.lineID == first.lineID }?.name ?? first.lineID)
                     : "往\(first.destinationName)")
                    .font(.body.weight(.bold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if liveActivityEnabled && trains.contains(where: { $0.departureDate != nil }) {
                    Button {
                        Task { await addToLiveActivity(first) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                                .font(.caption.weight(.bold))
                            Text("動態島")
                                .font(.caption.weight(.bold))
                        }
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                        .background(palette.accentSoft)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("把往\(first.destinationName)下一班加入動態島")
                }
            }
            ForEach(trains) { train in
                HStack(spacing: 8) {
                    Text(train.timeText)
                        .font(train.isArriving ? .title3.weight(.heavy) : .body.weight(.bold))
                        .foregroundStyle(train.isArriving
                                         ? Color(hex: 0x16A34A) : palette.primaryText)
                    Spacer()
                    Text(train.source.rawValue)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.chip)
                        .clipShape(Capsule())
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(palette, cornerRadius: 18)
    }

    private func addToLiveActivity(_ train: NextTrain) async {
        let message = await LiveActivityManager.shared.startMetro(
            system: station.system, stationID: station.stationID,
            stationName: "\(station.name)站",
            destinationName: train.destinationName,
            lineColorHex: lineColorMap[train.lineID] ?? nil)
        liveActivityMessage = message ?? "已加入動態島。倒數依預估時間本地進行，回到 App 會重新抓最新下一班更新。"
    }

    // MARK: 首末班

    private var firstLastSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "首末班", systemImage: "moon.fill", palette: palette)
            if let firstLastError {
                RetryErrorCard(message: firstLastError, palette: palette) {
                    Task { await loadFirstLast() }
                }
            } else if firstLastRows.isEmpty && !isLoading {
                EmptyHintCard(systemImage: "moon",
                              title: "查無首末班資料",
                              message: "此站可能沒有首末班時刻表。",
                              palette: palette)
            } else {
                ForEach(firstLastRows) { row in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Color(hexString: lineColorMap[row.lineID] ?? nil))
                            .frame(width: 11, height: 11)
                        Text("往\(row.destinationName)")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                        Spacer()
                        Text("首班 \(row.firstTime ?? "—") · 末班 \(row.lastTime ?? "—")")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.secondaryText)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .cardSurface(palette, cornerRadius: 16)
                }
            }
        }
    }

    // MARK: 附近 YouBike

    private var nearbyBikesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "出站附近 YouBike", systemImage: "bicycle",
                          trailing: "即時車數", palette: palette)
            if let bikesError {
                RetryErrorCard(message: bikesError, palette: palette) {
                    Task { await loadNearbyBikes() }
                }
            } else if nearbyBikes.isEmpty && !isLoading {
                EmptyHintCard(systemImage: "bicycle",
                              title: "附近查無 YouBike 站",
                              message: "車站周邊 1 公里內沒有站點。",
                              palette: palette)
            } else {
                ForEach(nearbyBikes) { item in
                    BikeStationRow(station: item.station, distance: item.distance,
                                   availability: item.availability,
                                   availabilityFailed: bikesAvailabilityFailed,
                                   lowThreshold: bikeLowThreshold, palette: palette)
                }
                if bikesAvailabilityFailed {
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

    // MARK: 載入

    private func loadAll() async {
        isLoading = true
        lines = await TransitAPI.shared.linesOfStation(system: station.system,
                                                       stationID: station.stationID)
        await loadNextTrains()
        await loadFirstLast()
        await loadNearbyBikes()
        isLoading = false
    }

    private func loadNextTrains() async {
        do {
            nextTrains = try await TransitAPI.shared.nextTrains(
                system: station.system, stationID: station.stationID,
                countPerDirection: metroNextCount)
            errorMessage = nil
            lastUpdated = Date()
        } catch {
            if nextTrains.isEmpty {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? "下一班查詢失敗，請稍後再試"
            }
        }
    }

    private func loadFirstLast() async {
        do {
            firstLastRows = try await TransitAPI.shared.firstLast(
                system: station.system, stationID: station.stationID)
            firstLastError = nil
        } catch {
            if firstLastRows.isEmpty {
                firstLastError = "首末班載入失敗（資料來源忙碌），不是沒有首末班資料。"
            }
        }
    }

    private func loadNearbyBikes() async {
        guard let coordinate = station.coordinate else {
            nearbyBikes = []
            return
        }
        // spatial 小查詢，不下載全量站名清單；部分成功不整段失敗
        let load = await TransitAPI.shared.nearbyBikes(
            latitude: coordinate.latitude, longitude: coordinate.longitude,
            radiusMeters: nearbyRadius * 2, limit: 4)
        if load.stationFetchFailed {
            if nearbyBikes.isEmpty {
                bikesError = "附近 YouBike 載入失敗（資料來源忙碌）。"
            }
            return
        }
        nearbyBikes = load.items
        bikesAvailabilityFailed = load.availabilityFailed
        bikesError = nil
    }
}

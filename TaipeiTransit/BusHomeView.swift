import SwiftUI
import CoreLocation

/// 公車分頁：沿用公車 App 首頁（Route 輕量搜尋、跳蛙名單、分類 chips、
/// 通勤卡、附近站牌、站牌看板），搜尋穩定不退回舊作法。
struct BusHomeView: View {
    @Binding var deepLinkDestination: RouteDestination?
    @Environment(\.activeTab) private var activeTab
    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore
    @EnvironmentObject private var locationManager: LocationManager

    @State private var keyword = ""
    @State private var results: [RouteSummary] = []
    @State private var hasSearched = false
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var pinETA: [String: String] = [:]
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.nearbyRadiusMeters) private var nearbyRadius = 500
    @AppStorage(SettingsKeys.etaDisplayMode) private var etaDisplayRaw = ETADisplayMode.minutes.rawValue
    @AppStorage(SettingsKeys.liveActivityEnabled) private var liveActivityEnabled = true
    @State private var liveActivityMessage: String?
    @State private var searchGeneration = 0
    @State private var lastSearchedKeyword = ""
    @FocusState private var searchFocused: Bool
    @State private var navigationPath = NavigationPath()
    @State private var nearbyStations: [NearbyStation] = []
    /// 站牌方向標示「往<終點>」（stationID → 標示），非同步推導後補上
    @State private var directionLabels: [String: String] = [:]
    @State private var nearbyLoaded = false
    @State private var nearbyFailed = false
    @State private var selectedStation: NearbyStation?
    @State private var alerts: [AlertEntry] = []
    @State private var alertsLoaded = false
    @State private var alertsFailed = false
    @State private var showAlerts = false
    @State private var popularLoadingRoute: String?
    /// 背景載入（附近站牌→通告）任務：搜尋時取消讓路，搜尋完再排回來
    @State private var backgroundTask: Task<Void, Never>?
    @State private var directionTask: Task<Void, Never>?
    @Environment(\.openURL) private var openURL

    private let popularRoutes = ["307", "667", "265", "668", "承德幹線", "羅斯福路幹線"]

    var body: some View {
        NavigationStack(path: $navigationPath) {
          ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    searchCard
                    categoryChips
                    if let errorMessage {
                        errorCard(errorMessage)
                            .id("searchError")
                    }
                    if isSearching || hasSearched {
                        resultsSection
                            .id("searchResults")
                    }
                    pinsSection
                    nearbySection
                    alertsSection
                    popularSection(proxy: proxy)
                    favoritesSection
                    if !store.recents.isEmpty {
                        recentsSection
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 32)
            }
            .background(AmbientBackground(palette: palette))
            .scrollDismissesKeyboard(.interactively)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: RouteDestination.self) { destination in
                RouteView(summary: destination.summary,
                          initialDirection: destination.initialDirection,
                          focusStopUID: destination.focusStopUID,
                          focusStopID: destination.focusStopID,
                          focusStopName: destination.focusStopName)
            }
            .alert("動態島", isPresented: Binding(
                get: { liveActivityMessage != nil },
                set: { if !$0 { liveActivityMessage = nil } })) {
                Button("好", role: .cancel) { liveActivityMessage = nil }
            } message: {
                Text(liveActivityMessage ?? "")
            }
            .sheet(item: $selectedStation) { station in
                StationBoardView(station: station) { summary, direction in
                    // sheet 關閉後再 push 路線頁
                    Task {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        navigationPath.append(
                            RouteDestination(summary: summary, initialDirection: direction))
                    }
                }
                .presentationDetents([.large])
            }
            .sheet(isPresented: $showAlerts) {
                alertsSheet
            }
            .refreshable {
                backgroundTask?.cancel()
                await loadPinETA()
                await loadNearby()
                await loadAlerts()
            }
            .task(id: keyword) {
                // 輸入即搜尋：停頓約 400ms 後自動查，空字串清除結果
                let query = keyword.trimmingCharacters(in: .whitespaces)
                if query.isEmpty {
                    searchGeneration += 1 // 讓進行中搜尋的部分結果回呼失效
                    isSearching = false
                    results = []
                    hasSearched = false
                    errorMessage = nil
                    lastSearchedKeyword = ""
                    return
                }
                if query == lastSearchedKeyword && hasSearched { return }
                if popularLoadingRoute == query { return }
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled { return }
                if query == lastSearchedKeyword && hasSearched { return }
                if popularLoadingRoute == query { return }
                await search()
            }
            .task(id: locationKey) {
                // 位置到位後才排背景載入（延後啟動，不跟搜尋/通勤搶）；背景分頁不排
                if activeTab == .bus && locationManager.location != nil && !nearbyLoaded && !isSearching {
                    scheduleBackgroundLoads()
                }
            }
            .task(id: deepLinkDestination) {
                // 從動態島點入：切到公車分頁後直接開啟該路線／方向／站牌
                guard let destination = deepLinkDestination else { return }
                try? await Task.sleep(nanoseconds: 150_000_000)
                navigationPath = NavigationPath()
                navigationPath.append(destination)
                deepLinkDestination = nil
            }
            .task(id: "\(activeTab == .bus)-\(refreshInterval)") {
                // 只有公車分頁被選取時才載通勤卡/自動刷新（避免與首頁重複打 pin ETA）；
                // 切回來立即更新一次，附近站牌與通告延後循序載入
                guard activeTab == .bus else { return }
                locationManager.requestIfNeeded()
                await loadPinETA()
                // 已載入的附近站牌/通告不會重打（schedule 內有 loaded 把關），
                // 第一次失敗的切回來會補載
                scheduleBackgroundLoads()
                await refreshLoop(intervalSeconds: refreshInterval) {
                    await loadPinETA()
                }
            }
          }
        }
    }

    // MARK: 品牌區

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "bus.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(palette.brandGradient)
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))


            VStack(alignment: .leading, spacing: 2) {
                Text(greetingText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text("公車")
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

    // MARK: 搜尋

    private var searchCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.bold))
                .foregroundStyle(palette.accent)
                .frame(width: 38, height: 38)
                .background(palette.accentSoft)
                .clipShape(Circle())

            TextField("輸入路線，如 307、667、承德", text: $keyword)
                .font(.body)
                .foregroundStyle(palette.primaryText)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .focused($searchFocused)
                .onSubmit { Task { await search() } }

            if !keyword.isEmpty {
                Button {
                    keyword = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜尋")
            }

            Button {
                searchFocused = false
                Task { await search() }
            } label: {
                Group {
                    if isSearching {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Text("搜尋")
                            .font(.subheadline.weight(.bold))
                    }
                }
                .foregroundStyle(.white)
                .frame(minWidth: 58, minHeight: 44)
                .background(palette.brandGradient)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
            .opacity(keyword.trimmingCharacters(in: .whitespaces).isEmpty ? 0.45 : 1)
            .accessibilityLabel("搜尋路線")
        }
        .padding(8)
        .cardSurface(palette, cornerRadius: 24, elevated: true)
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(searchFocused ? palette.accent : Color.clear, lineWidth: 1.6)
        )
    }


    /// 分類快捷鍵（比照台北等公車）：點了以該字搜尋，跳蛙走內建名單
    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RouteSearch.categories, id: \.self) { category in
                    Button {
                        searchFocused = false
                        if keyword == category {
                            // 關鍵字沒變不會觸發自動搜尋，直接強制查
                            Task { await search(force: true) }
                        } else {
                            keyword = category // 由 .task(id: keyword) 自動搜尋
                        }
                    } label: {
                        Text(category)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(keyword == category
                                             ? Color.white : palette.primaryText)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 38)
                            .background(keyword == category
                                        ? AnyShapeStyle(palette.brandGradient)
                                        : AnyShapeStyle(palette.accentSoft))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("搜尋\(category)分類路線")
                }
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
        }
        .scrollClipDisabled()
    }

    // MARK: 熱門路線磚格

    private func popularSection(proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "熱門路線", systemImage: "flame.fill", palette: palette)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12),
                                GridItem(.flexible(), spacing: 12)],
                      spacing: 12) {
                ForEach(popularRoutes, id: \.self) { route in
                    Button {
                        Task { await openPopularRoute(route, proxy: proxy) }
                    } label: {
                        VStack(spacing: 7) {
                            if popularLoadingRoute == route {
                                ProgressView()
                                    .tint(palette.accent)
                            } else {
                                Image(systemName: "bus.fill")
                                    .font(.body.weight(.bold))
                                    .foregroundStyle(palette.accent)
                            }
                            Text(route)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(palette.primaryText)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .frame(maxWidth: .infinity, minHeight: 72)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .glassCard(palette, cornerRadius: 18, interactive: true)
                    .disabled(popularLoadingRoute != nil)
                    .opacity(popularLoadingRoute != nil && popularLoadingRoute != route ? 0.55 : 1)
                    .accessibilityLabel("開啟 \(route) 路線")
                }
            }
        }
    }

    /// 點熱門磚格：直接搜尋（不受 keyword 相同被擋），
    /// 精準比對只有一條就直接進路線頁；多條變體捲到搜尋結果讓使用者選；
    /// 查無/失敗捲到錯誤/結果區顯示友善訊息，不要沒反應。
    private func openPopularRoute(_ route: String, proxy: ScrollViewProxy) async {
        guard popularLoadingRoute == nil else { return }
        popularLoadingRoute = route
        searchFocused = false
        keyword = route
        defer { popularLoadingRoute = nil }

        let found = await search(force: true)
        guard let found else {
            // 搜尋失敗：錯誤卡在首頁上方，捲過去讓使用者看到
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo("searchError", anchor: .top)
            }
            return
        }
        let exactMatches = found.filter { $0.routeName == route }
        if exactMatches.count == 1, let only = exactMatches.first {
            navigationPath.append(RouteDestination(summary: only))
        } else if found.count == 1, let only = found.first {
            navigationPath.append(RouteDestination(summary: only))
        } else {
            // 多條變體或查無：捲到搜尋結果區（查無時結果區有友善提示）
            if found.isEmpty {
                errorMessage = "找不到「\(route)」這條路線，可能名稱與資料來源不一致，請用搜尋輸入關鍵字試試"
                hasSearched = false
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo("searchError", anchor: .top)
                }
            } else {
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo("searchResults", anchor: .top)
                }
            }
        }
    }

    // MARK: 附近站牌

    private var locationKey: String {
        guard let location = locationManager.location else {
            return locationManager.isDenied ? "denied" : "none"
        }
        // 位置移動約 100m 以上才重查，避免 GPS 抖動一直打 API
        return String(format: "%.3f,%.3f",
                      location.coordinate.latitude, location.coordinate.longitude)
    }

    private var nearbySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "附近站牌", systemImage: "location.fill",
                          trailing: nearbyStations.isEmpty ? nil : "點站牌看各路線到站",
                          palette: palette)
            if locationManager.isDenied {
                HStack(spacing: 14) {
                    Image(systemName: "location.slash.fill")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .frame(width: 48, height: 48)
                        .background(palette.accentSoft)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("開啟定位看附近站牌")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(palette.primaryText)
                        Text("允許定位後，這裡會列出你附近的站牌與各路線到站時間。")
                            .font(.footnote)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button("開啟") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(palette.brandGradient)
                    .clipShape(Capsule())
                }
                .padding(16)
                .glassCard(palette, cornerRadius: 20)
            } else if !nearbyLoaded {
                HStack(spacing: 12) {
                    ProgressView().tint(palette.accent)
                    Text("尋找附近站牌中…")
                        .font(.subheadline)
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                }
                .padding(18)
                .glassCard(palette, cornerRadius: 20)
            } else if nearbyStations.isEmpty {
                EmptyHintCard(systemImage: "mappin.slash",
                              title: nearbyFailed ? "附近站牌載入失敗" : "附近沒有站牌",
                              message: nearbyFailed ? "下拉重新整理再試一次。"
                                                    : "你可能不在雙北範圍內，先用搜尋找路線吧。",
                              palette: palette)
            } else {
                ForEach(nearbyStations) { station in
                    nearbyCard(station)
                }
            }
        }
    }

    private func nearbyCard(_ station: NearbyStation) -> some View {
        Button {
            var selected = station
            selected.directionLabel = directionLabels[station.id]
            selectedStation = selected
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    Image(systemName: "mappin.circle.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(palette.accent)
                    Text(station.name)
                        .font(.body.weight(.bold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    CityTag(city: station.city, palette: palette, labelOverride: station.cityLabel)
                    Spacer(minLength: 4)
                    Text(station.distanceText)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(palette.accent)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(palette.secondaryText)
                }
                // 方向標示：往<終點> 優先，推導不到退回地址（已去掉方位括號）
                if let directionText = directionLabels[station.id] ?? station.cleanAddress {
                    HStack(spacing: 5) {
                        Image(systemName: "signpost.right.fill")
                            .font(.caption.weight(.bold))
                        Text(directionText)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(directionLabels[station.id] != nil
                                     ? palette.accent : palette.secondaryText)
                    .padding(.leading, 34)
                }
                if !station.routeNames.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(station.routeNames.prefix(5)), id: \.self) { route in
                            Text(route)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(palette.accentSoft)
                                .clipShape(Capsule())
                        }
                        if station.routeNames.count > 5 {
                            Text("+\(station.routeNames.count - 5)")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.secondaryText)
                        }
                    }
                }
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassCard(palette, cornerRadius: 18, interactive: true)
        .accessibilityLabel("\(station.name)\(directionLabels[station.id].map { "，\($0)" } ?? "")，距離約 \(station.distanceText)，點按看各路線到站")
    }

    // MARK: 營運通告摘要

    private var alertsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "營運通告", systemImage: "megaphone.fill", palette: palette)
            if !alertsLoaded {
                HStack(spacing: 12) {
                    ProgressView().tint(palette.accent)
                    Text("確認營運狀況中…")
                        .font(.subheadline)
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                }
                .padding(18)
                .glassCard(palette, cornerRadius: 20)
            } else if alertsFailed {
                EmptyHintCard(systemImage: "megaphone",
                              title: "營運通告暫時無法取得",
                              message: "下拉重新整理再試一次。",
                              palette: palette)
            } else if alerts.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color(hex: 0x16A34A))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("目前營運正常")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(palette.primaryText)
                        Text("雙北公車目前沒有生效中的營運通告")
                            .font(.footnote)
                            .foregroundStyle(palette.secondaryText)
                    }
                    Spacer()
                }
                .padding(16)
                .glassCard(palette, cornerRadius: 20)
            } else {
                Button {
                    showAlerts = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(palette.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(alerts.count) 則營運通告生效中")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(palette.primaryText)
                            Text(alerts.first?.Title ?? "")
                                .font(.footnote)
                                .foregroundStyle(palette.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text("查看")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(palette.accent)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(palette.secondaryText)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .glassCard(palette, cornerRadius: 20, interactive: true)
            }
        }
    }

    private var alertsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(alerts) { alert in
                        WarningCard(systemImage: "exclamationmark.triangle.fill",
                                    title: alert.Title ?? "營運通告",
                                    message: alert.Description ?? "",
                                    palette: palette)
                    }
                }
                .padding(18)
            }
            .background(AmbientBackground(palette: palette))
            .navigationTitle("營運通告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showAlerts = false }
                        .fontWeight(.bold)
                }
            }
        }
    }

    private func errorCard(_ message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.footnote)
                .foregroundStyle(palette.primaryText)
            Spacer()
            Button("重試") { Task { await search(force: true) } }
                .font(.footnote.weight(.bold))
                .foregroundStyle(palette.accent)
                .frame(minHeight: 44)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(palette.warningSoft)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(palette.warning.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: 路線卡片列（搜尋結果 / 收藏 / 最近查詢共用）

    private var resultsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "搜尋結果", systemImage: "magnifyingglass",
                          trailing: isSearching ? "搜尋中…" : "\(results.count) 條路線",
                          palette: palette)
            if isSearching && results.isEmpty {
                HStack(spacing: 12) {
                    ProgressView()
                        .tint(palette.accent)
                    Text("正在查詢臺北與新北路線…")
                        .font(.subheadline)
                        .foregroundStyle(palette.secondaryText)
                    Spacer()
                }
                .padding(18)
                .cardSurface(palette)
            } else if results.isEmpty {
                EmptyHintCard(systemImage: "bus",
                              title: "找不到符合的路線",
                              message: "確認一下路線名稱，或試試只輸入數字，例如 307。",
                              palette: palette)
            } else {
                ForEach(results) { summary in
                    routeCard(summary)
                }
            }
        }
    }

    private var favoritesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "收藏路線", systemImage: "star.fill", palette: palette)
            if store.favorites.isEmpty {
                EmptyHintCard(systemImage: "star",
                              title: "還沒有收藏路線",
                              message: "搜尋結果或路線頁點星號，就能把常用路線放在這裡一鍵開啟。",
                              palette: palette)
            } else {
                ForEach(store.favorites) { summary in
                    routeCard(summary)
                }
            }
        }
    }

    private var recentsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "最近查詢", systemImage: "clock.arrow.circlepath", palette: palette)
            ForEach(store.recents) { summary in
                routeCard(summary)
            }
        }
    }

    private func routeCard(_ summary: RouteSummary) -> some View {
        HStack(spacing: 6) {
            NavigationLink(value: RouteDestination(summary: summary)) {
                HStack(spacing: 13) {
                    RouteBadge(name: summary.routeName, palette: palette)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(routeEndpoints(summary))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                        CityTag(city: summary.city, palette: palette)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(palette.secondaryText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            FavoriteStarButton(summary: summary, palette: palette)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .cardSurface(palette, cornerRadius: 18)
    }

    private func routeEndpoints(_ summary: RouteSummary) -> String {
        if summary.departure.isEmpty && summary.destination.isEmpty {
            return "點按查看即時到站"
        }
        if summary.departure.isEmpty { return "往\(summary.destination)" }
        if summary.destination.isEmpty { return summary.departure }
        return "\(summary.departure) → \(summary.destination)"
    }

    // MARK: 通勤卡片

    private var pinsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "通勤卡片", systemImage: "pin.fill",
                          trailing: store.pins.isEmpty || refreshInterval == 0 ? nil : "每 \(refreshInterval) 秒更新",
                          palette: palette)
            if store.pins.isEmpty {
                EmptyHintCard(systemImage: "pin",
                              title: "把常搭的站牌釘在這裡",
                              message: "進入路線頁，點站牌右邊的圖釘，這裡就會即時顯示你的公車還有幾分鐘到。",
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
            initialDirection: pin.direction
        )) {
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
                VStack(alignment: .trailing, spacing: 6) {
                    ETAPill(text: pinETA[pin.id] ?? "讀取中…", palette: palette, onGradient: true)
                    HStack(spacing: 2) {
                        Text("查看路線")
                            .font(.caption2.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(Color.white.opacity(0.75))
                }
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
                    Task {
                        let message = await LiveActivityManager.shared.startBus(
                            routeName: pin.routeName, city: pin.city,
                            direction: pin.direction, destination: pin.destination,
                            stopUID: pin.stopUID, stopID: pin.stopID,
                            stopName: pin.stopName)
                        liveActivityMessage = message
                            ?? "已加入動態島。倒數依預估到站時間本地進行，回到 App 會重新抓最新 ETA 更新。"
                    }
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

    // MARK: 動作

    /// 背景載入排程：延後一下再循序載附近站牌→通告；
    /// 搜尋開始時取消（讓節流名額給搜尋），搜尋結束後再排回來。
    private func scheduleBackgroundLoads(delaySeconds: Double = 0.8) {
        backgroundTask?.cancel()
        backgroundTask = Task {
            if delaySeconds > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            if Task.isCancelled || isSearching { return }
            if !nearbyLoaded {
                await loadNearby()
            }
            if Task.isCancelled || isSearching { return }
            if !alertsLoaded {
                await loadAlerts()
            }
        }
    }

    /// 回傳搜尋結果；失敗回 nil（errorMessage 已設定），被新搜尋取代也回 nil。
    /// 雙市部分結果先顯示；逾時/失敗時已顯示的部分結果保留不蓋掉。
    @discardableResult
    private func search(force: Bool = false) async -> [RouteSummary]? {
        let query = keyword.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return nil }
        if !force, query == lastSearchedKeyword, hasSearched {
            return results
        }
        // 搜尋優先：取消背景載入與方向推導，騰出節流名額
        backgroundTask?.cancel()
        directionTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        isSearching = true
        errorMessage = nil
        results = []
        hasSearched = true
        defer {
            if generation == searchGeneration {
                isSearching = false
                // 背景載入還沒完成就排回來（延後，不跟剛結束的搜尋擠）
                if !nearbyLoaded || !alertsLoaded {
                    scheduleBackgroundLoads(delaySeconds: 1.5)
                }
            }
        }
        do {
            let found = try await APIClient.shared.searchRoutes(keyword: query) { partial in
                // 部分結果先顯示（舊搜尋的回呼不蓋新搜尋）
                guard generation == searchGeneration else { return }
                results = partial
            }
            guard generation == searchGeneration, !Task.isCancelled else { return nil }
            results = found
            hasSearched = true
            lastSearchedKeyword = query
            return found
        } catch is CancellationError {
            return nil
        } catch {
            guard generation == searchGeneration, !Task.isCancelled else { return nil }
            if results.isEmpty {
                hasSearched = false
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? "搜尋失敗，請稍後再試"
                return nil
            }
            // 已有部分結果：保留顯示，提示另一邊忙碌可重試
            errorMessage = "部分結果已顯示，資料來源忙碌中，點重試可再查一次"
            lastSearchedKeyword = query
            return results
        }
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
        return formatter.string(from: Date()) + " · 即時到站"
    }

    private func loadNearby() async {
        guard let location = locationManager.location else { return }
        nearbyFailed = false
        do {
            // 雙市循序查、一邊成功先顯示（onPartial），不整段失敗
            var found = try await APIClient.shared.nearbyStations(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                radius: nearbyRadius) { partial in
                nearbyStations = Array(partial.prefix(5))
                nearbyLoaded = true
            }
            if found.isEmpty {
                found = try await APIClient.shared.nearbyStations(
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    radius: nearbyRadius * 2) { partial in
                    nearbyStations = Array(partial.prefix(5))
                    nearbyLoaded = true
                }
            }
            nearbyStations = Array(found.prefix(5))
            nearbyLoaded = true
            // 清單先顯示，方向標示非同步補上（低優先，每座至多查兩條路線站序）
            let displayed = nearbyStations
            directionTask?.cancel()
            directionTask = Task {
                for station in displayed where directionLabels[station.id] == nil {
                    if Task.isCancelled { return }
                    if let label = await APIClient.shared.directionLabel(for: station) {
                        directionLabels[station.id] = label
                    }
                }
            }
        } catch is CancellationError {
            // 被搜尋取消：不標失敗，搜尋結束後會重新排程
            return
        } catch {
            if nearbyStations.isEmpty {
                nearbyFailed = true
            }
            nearbyLoaded = true
        }
    }

    private func loadAlerts() async {
        // 雙市循序查、一邊成功先顯示，不跟搜尋搶名額（API 層低優先）
        var collected: [AlertEntry] = []
        var anySuccess = false
        for city in City.allCases {
            if Task.isCancelled { return }
            if let entries = try? await APIClient.shared.alerts(city: city) {
                anySuccess = true
                collected += entries
                var seen = Set<String>()
                alerts = collected
                    .filter { $0.isActiveNow }
                    .filter { seen.insert($0.id + ($0.Title ?? "")).inserted }
                alertsFailed = false
                alertsLoaded = true
            }
        }
        if Task.isCancelled { return }
        if !anySuccess {
            alertsFailed = true
            alerts = []
        }
        alertsLoaded = true
    }

    private func loadPinETA() async {
        if isSearching { return } // 搜尋進行中先讓路，下個刷新週期再補
        // 同一路線＋縣市的多張通勤卡合併成一次 ETA 請求，減少打 TDX 的次數
        var groups: [String: [CommutePin]] = [:]
        for pin in store.pins {
            groups["\(pin.cityRaw)|\(pin.routeName)", default: []].append(pin)
        }
        for pins in groups.values {
            guard let first = pins.first else { continue }
            do {
                let entries = try await APIClient.shared.eta(routeName: first.routeName,
                                                             city: first.city)
                for pin in pins {
                    let match = entries.first {
                        ($0.Direction ?? 0) == pin.direction
                            && (($0.StopUID != nil && $0.StopUID == pin.stopUID)
                                || ($0.StopID != nil && $0.StopID == pin.stopID)
                                || $0.StopName?.text == pin.stopName)
                    }
                    pinETA[pin.id] = match?.displayText(mode: ETADisplayMode(rawValue: etaDisplayRaw) ?? .minutes) ?? "—"
                }
            } catch {
                for pin in pins where pinETA[pin.id] == nil {
                    pinETA[pin.id] = "讀取失敗"
                }
            }
        }
    }
}

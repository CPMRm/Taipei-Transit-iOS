import SwiftUI
import CoreLocation

@MainActor
final class RouteViewModel: ObservableObject {
    let summary: RouteSummary

    @Published var stopsByDirection: [Int: [BusStop]] = [:]
    @Published var direction: Int = 0
    @Published var etaEntries: [ETAEntry] = []
    /// ETA 抓回來的時間，顯示分鐘數時本地遞減推估（不打 API）
    @Published var etaFetchedAt: Date?
    @Published var vehicles: [VehiclePosition] = []
    @Published var shapeByDirection: [Int: [CLLocationCoordinate2D]] = [:]
    @Published var alerts: [AlertEntry] = []
    @Published var lastBusByDirection: [Int: String] = [:]
    @Published var hasSchedule = false
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var lastUpdated: Date?
    /// 車輛清單這次回空、暫時保留上一份位置顯示中（地圖標記半透明＋提示）
    @Published var vehiclesStale = false

    private var routeID: String?
    /// 連續回空陣列的次數（防 TDX GPS 單筆掉線造成標記閃爍消失）
    private var emptyVehicleStreak = 0
    private var emptyETAStreak = 0

    init(summary: RouteSummary) {
        self.summary = summary
    }

    var directions: [Int] { stopsByDirection.keys.sorted() }
    var stops: [BusStop] { stopsByDirection[direction] ?? [] }
    var currentVehicles: [VehiclePosition] {
        vehicles.filter { ($0.Direction ?? 0) == direction && $0.coordinate != nil }
    }
    var polyline: [CLLocationCoordinate2D] {
        if let shape = shapeByDirection[direction], shape.count > 1 {
            return shape
        }
        // Shape 失敗或無資料時退回站牌連線（與網站一致）
        return stops.compactMap { $0.coordinate }
    }

    func destinationName(for dir: Int) -> String {
        stopsByDirection[dir]?.last?.name ?? ""
    }

    func eta(for stop: BusStop) -> ETAEntry? {
        etaEntries.first {
            ($0.Direction ?? 0) == direction
                && (($0.StopUID != nil && $0.StopUID == stop.StopUID)
                    || ($0.StopID != nil && $0.StopID == stop.StopID)
                    || $0.StopName?.text == stop.name)
        }
    }

    private func hasBus(_ dir: Int) -> Bool {
        vehicles.contains { ($0.Direction ?? 0) == dir }
            || etaEntries.contains {
                ($0.Direction ?? 0) == dir && ($0.StopStatus ?? 0) == 0 && $0.EstimateTime != nil
            }
    }

    /// ETA 是否顯示舊車輛所在方向仍有車在跑（正常營運且有預估時間）。
    /// 車輛清單回空時用來判斷是 GPS 掉線還是真的沒車。
    private var etaIndicatesBusRunning: Bool {
        let vehicleDirections = Set(vehicles.map { $0.Direction ?? 0 })
        return etaEntries.contains {
            vehicleDirections.contains($0.Direction ?? 0)
                && ($0.StopStatus ?? 0) == 0 && $0.EstimateTime != nil
        }
    }

    func load(initialDirection: Int?) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let entries = try await APIClient.shared.stopsOfRoute(
                routeName: summary.routeName, city: summary.city)
            routeID = entries.first?.RouteID
            var grouped: [Int: [BusStop]] = [:]
            for entry in entries {
                let dir = entry.Direction ?? 0
                let stops = (entry.Stops ?? []).sorted { $0.sequence < $1.sequence }
                // 同方向多筆（支線變體）時取站數最多的一筆
                if stops.count > (grouped[dir]?.count ?? 0) {
                    grouped[dir] = stops
                }
            }
            stopsByDirection = grouped
            if let initialDirection, grouped[initialDirection] != nil {
                direction = initialDirection
            } else if grouped[0] != nil {
                direction = 0
            } else {
                direction = grouped.keys.sorted().first ?? 0
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "載入路線失敗，請稍後再試"
            return
        }
        // 先即時 ETA／車輛讓主畫面出來，Shape/Alert/Schedule 輔助資料
        // 之後在背景補（失敗不擋），也避免一進頁面就同時打一堆請求觸發 429
        await refreshLive(autoSwitchDirection: initialDirection == nil)
        Task { await loadAuxiliary() }
    }

    /// Shape / Alert / Schedule 為輔助資料，失敗不擋主畫面
    private func loadAuxiliary() async {
        if let shapes = try? await APIClient.shared.shapes(
            routeName: summary.routeName, city: summary.city) {
            var byDirection: [Int: [CLLocationCoordinate2D]] = [:]
            for shape in shapes {
                let coords = shape.coordinates
                if coords.count > (byDirection[shape.Direction ?? 0]?.count ?? 0) {
                    byDirection[shape.Direction ?? 0] = coords
                }
            }
            shapeByDirection = byDirection
        }
        if let allAlerts = try? await APIClient.shared.alerts(city: summary.city) {
            alerts = allAlerts.filter {
                $0.applies(toRoute: summary.routeName, routeID: routeID)
            }
        }
        if let schedules = try? await APIClient.shared.schedules(
            routeName: summary.routeName, city: summary.city) {
            hasSchedule = !schedules.isEmpty
            var byDirection: [Int: String] = [:]
            for schedule in schedules {
                if let last = schedule.lastDepartureHHmm {
                    let dir = schedule.Direction ?? 0
                    if last > (byDirection[dir] ?? "") {
                        byDirection[dir] = last
                    }
                }
            }
            lastBusByDirection = byDirection
        }
    }

    private func applyETA(_ etaResult: [ETAEntry]) {
        // 防閃爍：TDX GPS 偶爾單筆掉線，成功回空陣列不代表真的沒車。
        // ETA 回空但舊資料非空時保留一週期，連續兩次空才真的清空，
        // 避免站牌時間閃一下消失。
        if !etaResult.isEmpty {
            etaEntries = etaResult
            etaFetchedAt = Date()
            emptyETAStreak = 0
        } else if !etaEntries.isEmpty && emptyETAStreak < 1 {
            emptyETAStreak += 1
        } else {
            etaEntries = []
            emptyETAStreak = 0
        }
    }

    /// 回傳 ETA 是否成功（自動刷新退避判斷用）。
    /// ETA 先、車輛後循序查：ETA 是主資料先顯示，不要與車輛平行打爆限流；
    /// 一個失敗（例如 429）保留另一個成功的資料，不要整體失敗讓畫面空白。
    @discardableResult
    func refreshLive(autoSwitchDirection: Bool,
                     includeVehicles: Bool = true) async -> Bool {
        let etaResult = try? await APIClient.shared.eta(
            routeName: summary.routeName, city: summary.city)
        // ETA 先套用顯示，再查車輛（下方統一處理 vehicleResult）
        if let etaResult {
            applyETA(etaResult)
        }
        // 車輛位置每 2 個刷新週期才抓（約 60 秒）：TDX 免費每分鐘只允許
        // 5 次/金鑰，ETA+車輛每週期都打會自己打爆；略過時保留舊位置顯示。
        let vehicleResult: [VehiclePosition]? = includeVehicles
            ? try? await APIClient.shared.vehicles(
                routeName: summary.routeName, city: summary.city)
            : nil
        // 車輛回空但舊位置非空、且 ETA 顯示舊車輛所在方向仍有車在跑時，
        // 保留上一份位置（標記半透明＋「位置更新中」提示）；
        // 連續兩次回空（約 30 秒）才真的清空。
        if let vehicleResult {
            if !vehicleResult.isEmpty {
                vehicles = vehicleResult
                emptyVehicleStreak = 0
                vehiclesStale = false
            } else if !vehicles.isEmpty && emptyVehicleStreak < 1
                        && etaIndicatesBusRunning {
                emptyVehicleStreak += 1
                vehiclesStale = true
            } else {
                vehicles = []
                emptyVehicleStreak = 0
                vehiclesStale = false
            }
        }
        if etaResult != nil || vehicleResult != nil {
            lastUpdated = Date()
            errorMessage = nil
            // 搜尋後自動切換到有車方向（只在初次載入判斷，與網站一致）
            if autoSwitchDirection {
                let other = 1 - direction
                if stopsByDirection[other] != nil, !hasBus(direction), hasBus(other) {
                    direction = other
                }
            }
        } else if etaEntries.isEmpty && vehicles.isEmpty {
            // 兩邊都失敗且沒有舊資料可顯示：友善訊息＋保留重新載入按鈕
            // （快取只存成功回應，重試會真的重打）
            errorMessage = "資料來源忙碌中，已自動重試仍無回應，請稍候再按重新載入"
        }
        return etaResult != nil
    }
}

struct RouteView: View {
    let summary: RouteSummary
    var initialDirection: Int? = nil
    var focusStopUID: String? = nil
    var focusStopID: String? = nil
    var focusStopName: String? = nil

    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: UserStore
    @EnvironmentObject private var locationManager: LocationManager
    @StateObject private var viewModel: RouteViewModel
    @State private var selectedVehicle: VehiclePosition?
    /// 點站牌列選取的站（地圖放大置中＋標記高亮＋列選取狀態）
    @State private var selectedStopID: String?
    @State private var focusCoordinate: CLLocationCoordinate2D?
    @State private var focusRequest = 0
    @State private var fitRequest = 0
    @State private var mapVisible = false
    /// 地圖放大時目前方向在可視範圍外的車輛數（整合進「顯示全路線」鈕提示）
    @State private var offscreenVehicleCount = 0
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.etaDisplayMode) private var etaDisplayRaw = ETADisplayMode.minutes.rawValue
    @AppStorage(SettingsKeys.liveActivityEnabled) private var liveActivityEnabled = true
    @State private var liveActivityMessage: String?
    @State private var isVisible = false

    private var etaMode: ETADisplayMode {
        ETADisplayMode(rawValue: etaDisplayRaw) ?? .minutes
    }

    init(summary: RouteSummary, initialDirection: Int? = nil,
         focusStopUID: String? = nil, focusStopID: String? = nil,
         focusStopName: String? = nil) {
        self.summary = summary
        self.initialDirection = initialDirection
        self.focusStopUID = focusStopUID
        self.focusStopID = focusStopID
        self.focusStopName = focusStopName
        _viewModel = StateObject(wrappedValue: RouteViewModel(summary: summary))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard
                    if viewModel.directions.count > 1 {
                        directionPicker
                    }
                    ForEach(viewModel.alerts) { alert in
                        WarningCard(systemImage: "exclamationmark.triangle.fill",
                                    title: alert.Title ?? "營運通告",
                                    message: alert.Description ?? "",
                                    palette: palette)
                    }
                    if let warning = lastBusWarning {
                        WarningCard(systemImage: "moon.fill",
                                    title: nil,
                                    message: warning,
                                    palette: palette)
                    }
                    if viewModel.isLoading && viewModel.stops.isEmpty {
                        loadingCard
                    }
                    if let error = viewModel.errorMessage {
                        errorCard(error)
                    }
                    if !viewModel.stops.isEmpty {
                        mapCard(proxy: proxy)
                            .id("routeMap")
                        stopsCard(proxy: proxy)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(AmbientBackground(palette: palette))
            .navigationTitle("\(summary.routeName) · \(summary.city.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable {
                await viewModel.refreshLive(autoSwitchDirection: false)
            }
            .sheet(item: $selectedVehicle) { vehicle in
                VehicleDetailView(vehicle: vehicle, city: summary.city)
                    .presentationDetents([.height(320)])
            }
            .task {
                locationManager.requestIfNeeded()
                await viewModel.load(initialDirection: initialDirection)
                store.recordRecent(filledSummary)
                // 從動態島點入：直接選取該站並捲動到站牌列
                if let stop = viewModel.stops.first(where: {
                    ($0.StopUID != nil && $0.StopUID == focusStopUID)
                        || ($0.StopID != nil && $0.StopID == focusStopID)
                        || (focusStopName != nil && $0.name == focusStopName)
                }) {
                    selectStop(stop, proxy: proxy, focusMap: false)
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo("stop-\(stop.id)", anchor: .center)
                    }
                }
            }
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .task(id: "\(isVisible)-\(refreshInterval)") {
                // 只在路線頁可見時自動更新（切走分頁停掉，不在背景打 API）；
                // 失敗退避 60→120 秒，不要持續撞限流，成功恢復設定間隔。
                // 只更新資料、不動地圖 camera，使用者放大的地圖不會被拉回去。
                guard isVisible, refreshInterval > 0 else { return }
                let interval = max(30, refreshInterval)
                if !viewModel.stops.isEmpty {
                    await viewModel.refreshLive(autoSwitchDirection: false)
                }
                var delay = interval
                var cycle = 0
                while !Task.isCancelled {
                    try? await Task.sleep(
                        nanoseconds: UInt64(delay) * 1_000_000_000)
                    if Task.isCancelled { break }
                    cycle += 1
                    // 車輛位置隔一個週期才抓（約 60 秒），ETA 每週期
                    let ok = await viewModel.refreshLive(
                        autoSwitchDirection: false,
                        includeVehicles: cycle % 2 == 0)
                    delay = ok ? interval : (delay < 60 ? 60 : 120)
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

    private var filledSummary: RouteSummary {
        var result = summary
        if result.departure.isEmpty {
            result.departure = viewModel.stopsByDirection[0]?.first?.name ?? ""
        }
        if result.destination.isEmpty {
            result.destination = viewModel.destinationName(for: 0)
        }
        return result
    }

    // MARK: 頂部路線卡

    private var headerCard: some View {
        HStack(spacing: 14) {
            RouteBadge(name: summary.routeName, palette: palette, large: true)
            VStack(alignment: .leading, spacing: 5) {
                Text(endpointsText)
                    .font(.body.weight(.bold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(2)
                HStack(spacing: 7) {
                    CityTag(city: summary.city, palette: palette)
                    if !viewModel.stops.isEmpty {
                        infoChip(icon: "mappin.and.ellipse",
                                 text: "\(viewModel.stops.count) 站")
                    }
                    if !viewModel.currentVehicles.isEmpty {
                        infoChip(icon: "bus.fill",
                                 text: "\(viewModel.currentVehicles.count) 輛行駛中")
                    }
                }
            }
            Spacer(minLength: 4)
            FavoriteStarButton(summary: filledSummary, palette: palette)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(palette, cornerRadius: 20, elevated: true)
    }

    private var endpointsText: String {
        let filled = filledSummary
        if filled.departure.isEmpty && filled.destination.isEmpty {
            return "即時到站資訊"
        }
        if filled.departure.isEmpty { return "往\(filled.destination)" }
        if filled.destination.isEmpty { return filled.departure }
        return "\(filled.departure) → \(filled.destination)"
    }

    private func infoChip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(text)
                .font(.caption.weight(.semibold))
        }
        .foregroundStyle(palette.secondaryText)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.chip)
        .clipShape(Capsule())
    }

    // MARK: 方向膠囊切換

    private var directionPicker: some View {
        HStack(spacing: 6) {
            ForEach(viewModel.directions, id: \.self) { dir in
                let isSelected = viewModel.direction == dir
                Button {
                    guard viewModel.direction != dir else { return }
                    withAnimation(.easeInOut(duration: 0.22)) {
                        viewModel.direction = dir
                        // 方向切換清除選取站，地圖由 fitKey 變化回到全路線
                        selectedStopID = nil
                        focusCoordinate = nil
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.right.circle.fill")
                            .font(.subheadline.weight(.bold))
                        Text("往\(viewModel.destinationName(for: dir))")
                            .font(.subheadline.weight(.bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? Color.white : palette.secondaryText)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Capsule())
                    .glassPill(palette, tint: isSelected ? palette.accentDeep : nil)
                    .opacity(isSelected ? 1 : 0.85)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("往\(viewModel.destinationName(for: dir))方向")
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(5)
        .glassPill(palette)
    }

    // MARK: 地圖卡

    private func mapCard(proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                RouteMapView(
                    stops: viewModel.stops,
                    vehicles: viewModel.currentVehicles,
                    polyline: viewModel.polyline,
                    nearestStopID: nearestStop?.id,
                    selectedStopID: selectedStopID,
                    fitKey: "\(summary.id)|\(viewModel.direction)",
                    fitRequest: fitRequest,
                    focusCoordinate: focusCoordinate,
                    focusRequest: focusRequest,
                    vehiclesStale: viewModel.vehiclesStale,
                    onOffscreenVehicleCountChange: { count in
                        if offscreenVehicleCount != count {
                            offscreenVehicleCount = count
                        }
                    }
                ) { vehicle in
                    selectedVehicle = vehicle
                } onStopTap: { stop in
                    // 點地圖標記：選取該站並捲動站牌列到該站（不動地圖 camera）
                    selectStop(stop, proxy: proxy, focusMap: false)
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo("stop-\(stop.id)", anchor: .center)
                    }
                }
                .frame(height: 250)

                VStack(alignment: .trailing, spacing: 10) {
                    Button {
                        // 定位到使用者位置（約 500m 範圍）
                        if let location = locationManager.location {
                            selectedStopID = nil
                            focusCoordinate = location.coordinate
                            focusRequest += 1
                        } else {
                            locationManager.requestIfNeeded()
                        }
                    } label: {
                        Image(systemName: "location.fill")
                            .font(.body.weight(.bold))
                            .foregroundStyle(palette.accent)
                            .frame(width: 44, height: 44)
                            .glassPill(palette)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("定位到我的位置")

                    Button {
                        selectedStopID = nil
                        focusCoordinate = nil
                        fitRequest += 1
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: offscreenVehicleCount > 0
                                  ? "bus.fill"
                                  : "arrow.up.left.and.arrow.down.right")
                                .font(.caption.weight(.bold))
                            Text(offscreenVehicleCount > 0
                                 ? "\(offscreenVehicleCount) 輛車在畫面外・顯示全路線"
                                 : "顯示全路線")
                                .font(.caption.weight(.bold))
                        }
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                        .glassPill(palette)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(offscreenVehicleCount > 0
                                        ? "\(offscreenVehicleCount) 輛車在畫面外，顯示全路線範圍"
                                        : "顯示全路線範圍")
                }
                .padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

            HStack(spacing: 7) {
                Image(systemName: "location.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.accent)
                Text(mapFooterText)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
                Spacer()
                if let updated = viewModel.lastUpdated {
                    Text("更新 \(updated.formatted(date: .omitted, time: .standard))")
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                }
                Button {
                    Task { await viewModel.refreshLive(autoSwitchDirection: false) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(palette.accent)
                        .frame(width: 40, height: 40)
                        .background(palette.chip)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("立即更新即時資料")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .cardSurface(palette, cornerRadius: 20, elevated: true)
        .onAppear { mapVisible = true }
        .onDisappear { mapVisible = false }
    }

    private var mapFooterText: String {
        let staleHint = viewModel.vehiclesStale ? " · 車輛位置更新中" : ""
        if let selectedStopID,
           let stop = viewModel.stops.first(where: { $0.id == selectedStopID }) {
            return "已定位到「\(stop.name)」\(staleHint)"
        }
        return "往\(viewModel.destinationName(for: viewModel.direction)) · 點站牌可在地圖上定位\(staleHint)"
    }

    // MARK: 站牌時間軸

    private func stopsCard(proxy: ScrollViewProxy) -> some View {
        // 每 30 秒本地重繪一次，ETA 分鐘數依抓取時間遞減，不打 API
        TimelineView(.periodic(from: .now, by: 30)) { context in
            stopsContent(proxy: proxy, now: context.date)
        }
    }

    private func stopsContent(proxy: ScrollViewProxy, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(title: "站牌", systemImage: "list.bullet",
                          trailing: "\(viewModel.stops.count) 站 · 點站牌定位地圖",
                          palette: palette)
                .padding(.bottom, 8)

            ForEach(Array(viewModel.stops.enumerated()), id: \.element.id) { index, stop in
                stopRow(stop, isFirst: index == 0,
                        isLast: index == viewModel.stops.count - 1,
                        proxy: proxy, now: now)
            }
        }
        .padding(16)
        .cardSurface(palette, cornerRadius: 20)
    }

    private func stopRow(_ stop: BusStop, isFirst: Bool, isLast: Bool,
                         proxy: ScrollViewProxy, now: Date = Date()) -> some View {
        let eta = viewModel.eta(for: stop)
        let etaElapsed = viewModel.etaFetchedAt.map {
            max(0, now.timeIntervalSince($0))
        } ?? 0
        let isSelected = selectedStopID == stop.id
        let isNearest = stop.id == nearestStop?.id
        let pin = CommutePin(
            routeName: summary.routeName,
            cityRaw: summary.cityRaw,
            direction: viewModel.direction,
            destination: viewModel.destinationName(for: viewModel.direction),
            stopUID: stop.StopUID,
            stopID: stop.StopID,
            stopName: stop.name
        )
        return HStack(spacing: 4) {
            Button {
                selectStop(stop, proxy: proxy)
            } label: {
                HStack(spacing: 12) {
                    timelineDot(isFirst: isFirst, isLast: isLast,
                                isSelected: isSelected, isNearest: isNearest,
                                arriving: eta?.isArrivingSoon(elapsedSeconds: etaElapsed) == true)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(stop.name)
                                .font(.body.weight(isSelected || isNearest ? .bold : .semibold))
                                .foregroundStyle(palette.primaryText)
                                .lineLimit(1)
                            if isNearest {
                                Text("最近")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(palette.accentDeep)
                                    .clipShape(Capsule())
                            }
                        }
                        Text(stopSubtitle(stop, isNearest: isNearest))
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    ETAPill(text: eta?.displayText(mode: etaMode, elapsedSeconds: etaElapsed) ?? "—", palette: palette)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(stop.name)，\(eta?.displayText(mode: etaMode, elapsedSeconds: etaElapsed) ?? "無即時資訊")，點按在地圖上定位")

            if liveActivityEnabled && eta?.arrivalDate != nil {
                Button {
                    Task {
                        let message = await LiveActivityManager.shared.startBus(
                            routeName: summary.routeName, city: summary.city,
                            direction: viewModel.direction,
                            destination: viewModel.destinationName(for: viewModel.direction),
                            stopUID: stop.StopUID, stopID: stop.StopID,
                            stopName: stop.name)
                        liveActivityMessage = message
                            ?? "已加入動態島。倒數依預估到站時間本地進行，回到 App 會重新抓最新 ETA 更新。"
                    }
                } label: {
                    Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .frame(width: 40, height: 44)
                        .background(palette.accentSoft)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("把 \(summary.routeName) 在 \(stop.name) 的到站加入動態島")
            }
            pinButton(pin)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(isSelected ? palette.accentSoft : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isSelected ? palette.accent : Color.clear, lineWidth: 1.2)
        )
        .id("stop-\(stop.id)")
    }

    private func timelineDot(isFirst: Bool, isLast: Bool, isSelected: Bool,
                             isNearest: Bool, arriving: Bool) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(palette.accent.opacity(isFirst ? 0 : 0.35))
                .frame(width: 2.5, height: 12)
            ZStack {
                Circle()
                    .fill(isSelected || isNearest ? palette.accentDeep
                          : (arriving ? Color(hex: 0x16A34A) : palette.cardElevated))
                    .frame(width: isSelected ? 18 : 13, height: isSelected ? 18 : 13)
                Circle()
                    .stroke(isSelected || isNearest ? Color.white : palette.accent,
                            lineWidth: 2.2)
                    .frame(width: isSelected ? 18 : 13, height: isSelected ? 18 : 13)
            }
            Rectangle()
                .fill(palette.accent.opacity(isLast ? 0 : 0.35))
                .frame(width: 2.5)
                .frame(maxHeight: .infinity)
        }
        .frame(width: 24, height: 56)
    }

    private func stopSubtitle(_ stop: BusStop, isNearest: Bool) -> String {
        if isNearest, let distance = nearestDistance {
            return "第 \(stop.sequence) 站 · 距離約 \(distanceText(distance))"
        }
        return "第 \(stop.sequence) 站"
    }

    private func pinButton(_ pin: CommutePin) -> some View {
        let pinned = store.isPinned(pin)
        return Button {
            store.togglePin(pin)
        } label: {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.body.weight(.semibold))
                .foregroundStyle(pinned ? Color.white : palette.accent)
                .frame(width: 44, height: 44)
                .background {
                    if pinned {
                        Circle().fill(palette.brandGradient)
                    } else {
                        Circle().fill(palette.accentSoft)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pinned ? "取消釘選通勤卡片" : "釘選為通勤卡片")
    }

    /// 點站牌列：選取該站、地圖平滑放大置中（約 500m），
    /// 地圖不在可視範圍時捲動讓它露出來。圖釘按鈕是獨立按鈕，不會觸發這裡。
    private func selectStop(_ stop: BusStop, proxy: ScrollViewProxy, focusMap: Bool = true) {
        withAnimation(.easeInOut(duration: 0.22)) {
            selectedStopID = stop.id
        }
        if focusMap, let coordinate = stop.coordinate {
            focusCoordinate = coordinate
            focusRequest += 1
        }
        if focusMap && !mapVisible {
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo("routeMap", anchor: .top)
            }
        }
    }

    // MARK: 載入 / 錯誤

    private var loadingCard: some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(palette.accent)
            Text("載入路線與即時資料中…")
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
            Spacer()
        }
        .padding(18)
        .cardSurface(palette)
    }

    private func errorCard(_ message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.footnote)
                .foregroundStyle(palette.primaryText)
            Spacer()
            Button("重新載入") {
                Task { await viewModel.load(initialDirection: initialDirection) }
            }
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

    // MARK: 最近站牌 / 末班車

    private var nearestStop: BusStop? {
        guard let location = locationManager.location else { return nil }
        return viewModel.stops
            .compactMap { stop -> (BusStop, CLLocationDistance)? in
                guard let coordinate = stop.coordinate else { return nil }
                let stopLocation = CLLocation(latitude: coordinate.latitude,
                                              longitude: coordinate.longitude)
                return (stop, location.distance(from: stopLocation))
            }
            .min { $0.1 < $1.1 }?.0
    }

    private var nearestDistance: CLLocationDistance? {
        guard let location = locationManager.location,
              let coordinate = nearestStop?.coordinate else { return nil }
        return location.distance(from: CLLocation(latitude: coordinate.latitude,
                                                  longitude: coordinate.longitude))
    }

    private func distanceText(_ meters: CLLocationDistance) -> String {
        meters < 1000 ? "\(Int(meters.rounded())) 公尺"
                      : String(format: "%.1f 公里", meters / 1000)
    }

    private var lastBusWarning: String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei") ?? .current
        let now = Date()
        let hour = calendar.component(.hour, from: now)
        let minute = calendar.component(.minute, from: now)
        let nowMinutes = hour * 60 + minute

        if let last = viewModel.lastBusByDirection[viewModel.direction] {
            let parts = last.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2 else { return nil }
            let diff = parts[0] * 60 + parts[1] - nowMinutes
            if diff >= 0 && diff <= 45 {
                return "末班車將至：往\(viewModel.destinationName(for: viewModel.direction))末班 \(last) 發車"
            }
            if diff < 0 && diff >= -180 {
                return "往\(viewModel.destinationName(for: viewModel.direction))末班車已於 \(last) 發車"
            }
            return nil
        }
        // 無班表資料時保守提醒（與網站一致，不顯示推測時間）
        if !viewModel.hasSchedule && hour >= 22 {
            return "接近末班時段，請留意末班車時間"
        }
        return nil
    }
}

struct VehicleDetailView: View {
    let vehicle: VehiclePosition
    let city: City

    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var info: VehicleInfo?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
                        Image(systemName: "bus.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 54, height: 54)
                            .background(palette.brandGradient)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(vehicle.plate)
                                .font(.title2.weight(.heavy))
                                .foregroundStyle(palette.primaryText)
                            Text("即時車輛資訊")
                                .font(.footnote)
                                .foregroundStyle(palette.secondaryText)
                        }
                        Spacer()
                    }
                    .padding(16)
                    .cardSurface(palette, cornerRadius: 20, elevated: true)

                    VStack(spacing: 0) {
                        if let speed = vehicle.Speed {
                            detailRow(icon: "speedometer", title: "速度",
                                      value: "\(Int(speed.rounded())) km/h")
                        }
                        if let gps = vehicle.GPSTime {
                            detailRow(icon: "clock.fill", title: "GPS 時間",
                                      value: gpsTimeText(gps))
                        }
                        if let lowFloor = info?.IsLowFloor {
                            detailRow(icon: "figure.roll", title: "低地板",
                                      value: lowFloor ? "是" : "否")
                        }
                        if let electric = info?.IsElectric, electric {
                            detailRow(icon: "bolt.fill", title: "電動公車", value: "是")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .cardSurface(palette, cornerRadius: 20)
                }
                .padding(18)
            }
            .background(AmbientBackground(palette: palette))
            .navigationTitle("車輛資訊")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                info = try? await APIClient.shared.vehicleInfo(plate: vehicle.plate, city: city)
            }
        }
    }

    private func detailRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(palette.accent)
                .frame(width: 36, height: 36)
                .background(palette.accentSoft)
                .clipShape(Circle())
            Text(title)
                .foregroundStyle(palette.secondaryText)
            Spacer()
            Text(value)
                .fontWeight(.bold)
                .foregroundStyle(palette.primaryText)
        }
        .padding(.vertical, 9)
    }

    private func gpsTimeText(_ iso: String) -> String {
        let parts = iso.split(separator: "T")
        guard parts.count == 2 else { return iso }
        return String(parts[1].prefix(8))
    }
}

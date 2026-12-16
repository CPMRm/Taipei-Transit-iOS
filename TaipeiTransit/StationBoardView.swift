import SwiftUI

/// 站牌看板：該站位所有路線的即時到站（由近到遠），點班次進路線頁。
/// 資料作法比照網站：以站位 Stops 的 StopID 逐一查 ETA 後合併。
struct StationBoardView: View {
    let station: NearbyStation
    /// 點班次/路線時回呼首頁導航（sheet 關閉後 push 路線頁）
    var onSelectRoute: (RouteSummary, Int?) -> Void

    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [ETAEntry] = []
    /// 首頁還沒推導完就點進來時，看板自己補推導的方向標示
    @State private var derivedDirectionLabel: String?
    @State private var isLoading = true
    @State private var lastUpdated: Date?
    @State private var isVisible = false
    @AppStorage(SettingsKeys.refreshIntervalSeconds) private var refreshInterval = 30
    @AppStorage(SettingsKeys.etaDisplayMode) private var etaDisplayRaw = ETADisplayMode.minutes.rawValue

    private var etaMode: ETADisplayMode {
        ETADisplayMode(rawValue: etaDisplayRaw) ?? .minutes
    }

    /// 同路線同方向只留最快到的一筆，依到站時間排序（無車的排後面）
    private var boardRows: [ETAEntry] {
        var best: [String: ETAEntry] = [:]
        for entry in entries {
            guard let route = entry.RouteName?.text, !route.isEmpty else { continue }
            let key = "\(route)|\(entry.Direction ?? 0)"
            if let existing = best[key], sortKey(existing) <= sortKey(entry) {
                continue
            }
            best[key] = entry
        }
        return best.values.sorted { sortKey($0) < sortKey($1) }
    }

    private func sortKey(_ entry: ETAEntry) -> Int {
        if (entry.StopStatus ?? 0) == 0, let seconds = entry.EstimateTime {
            return seconds
        }
        return Int.max / 2 + (entry.StopStatus ?? 0)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard
                    if isLoading && entries.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView().tint(palette.accent)
                            Text("查詢各路線到站時間…")
                                .font(.subheadline)
                                .foregroundStyle(palette.secondaryText)
                            Spacer()
                        }
                        .padding(18)
                        .glassCard(palette, cornerRadius: 20)
                    } else if boardRows.isEmpty {
                        // ETA 查不到時退回經過路線清單，點了進路線頁
                        fallbackRoutes
                    } else {
                        ForEach(Array(boardRows.enumerated()), id: \.offset) { _, entry in
                            boardRow(entry)
                        }
                    }
                    if let lastUpdated {
                        Text("更新 \(lastUpdated.formatted(date: .omitted, time: .standard))" + (refreshInterval > 0 ? " · 每 \(refreshInterval) 秒自動更新" : " · 自動更新已關閉"))
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .padding(18)
            }
            .background(AmbientBackground(palette: palette))
            .navigationTitle("站牌看板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.bold)
                }
            }
            .refreshable { await load() }
            .task {
                if station.directionLabel == nil {
                    derivedDirectionLabel = await APIClient.shared.directionLabel(for: station)
                }
            }
            .task { await load() }
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .task(id: "\(isVisible)-\(refreshInterval)") {
                guard isVisible else { return }
                await refreshLoop(intervalSeconds: refreshInterval) {
                    await load()
                }
            }
        }
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "mappin.circle.fill")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(palette.brandGradient)
                .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(station.name)
                    .font(.title3.weight(.heavy))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                HStack(spacing: 7) {
                    CityTag(city: station.city, palette: palette, labelOverride: station.cityLabel)
                    Text("距離約 \(station.distanceText)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                    Text("\(station.routeNames.count) 條路線")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                }
                // 方向標示與首頁一致：往<終點> 優先，推導不到退回地址
                if let directionText = station.directionLabel ?? derivedDirectionLabel ?? station.cleanAddress {
                    HStack(spacing: 5) {
                        Image(systemName: "signpost.right.fill")
                            .font(.caption.weight(.bold))
                        Text(directionText)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle((station.directionLabel ?? derivedDirectionLabel) != nil
                                     ? palette.accent : palette.secondaryText)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(palette, cornerRadius: 20, elevated: true)
    }

    private func boardRow(_ entry: ETAEntry) -> some View {
        let routeName = entry.RouteName?.text ?? ""
        return Button {
            onSelectRoute(
                RouteSummary(routeName: routeName,
                             cityRaw: entry.sourceCityRaw ?? station.cityRaw(forRoute: routeName),
                             departure: "", destination: entry.DestinationStopName?.text ?? ""),
                entry.Direction
            )
            dismiss()
        } label: {
            HStack(spacing: 13) {
                RouteBadge(name: routeName, palette: palette)
                VStack(alignment: .leading, spacing: 4) {
                    Text(destinationText(entry))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                    if let plate = entry.PlateNumb, !plate.isEmpty, plate != "-1" {
                        Text("車輛 \(plate)")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                    }
                }
                Spacer(minLength: 6)
                ETAPill(text: entry.displayText(mode: etaMode), palette: palette)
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
        .glassCard(palette, cornerRadius: 18, interactive: true)
        .accessibilityLabel("\(routeName) \(destinationText(entry))，\(entry.displayText(mode: etaMode))")
    }

    private func destinationText(_ entry: ETAEntry) -> String {
        if let destination = entry.DestinationStopName?.text, !destination.isEmpty {
            return "往\(destination)"
        }
        return "往終點站"
    }

    private var fallbackRoutes: some View {
        VStack(alignment: .leading, spacing: 12) {
            EmptyHintCard(systemImage: "bus",
                          title: "目前查不到即時到站",
                          message: "可能是深夜無車或資料暫時無法取得，先看經過這個站的路線：",
                          palette: palette)
            ForEach(station.routeNames, id: \.self) { routeName in
                Button {
                    onSelectRoute(
                        RouteSummary(routeName: routeName,
                                     cityRaw: station.cityRaw(forRoute: routeName),
                                     departure: "", destination: ""),
                        nil
                    )
                    dismiss()
                } label: {
                    HStack(spacing: 13) {
                        RouteBadge(name: routeName, palette: palette)
                        Text("查看即時到站")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(palette.primaryText)
                        Spacer()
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
                .glassCard(palette, cornerRadius: 18, interactive: true)
            }
        }
    }

    private func load() async {
        let fetched = await APIClient.shared.etaForStation(station)
        entries = fetched
        isLoading = false
        lastUpdated = Date()
    }
}

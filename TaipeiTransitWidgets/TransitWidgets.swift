import WidgetKit
import SwiftUI
import AppIntents

// MARK: - 小工具設定參數（長按小工具 → 編輯小工具填寫）
// 不用 App Group：參數存在小工具設定裡，小工具自己打 API，
// 不依賴主 App 共享資料，簽名／安裝風險最低。

enum WidgetCityOption: String, AppEnum {
    case taipei = "Taipei"
    case newTaipei = "NewTaipei"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "縣市")
    }

    static var caseDisplayRepresentations: [WidgetCityOption: DisplayRepresentation] {
        [.taipei: "臺北市", .newTaipei: "新北市"]
    }
}

enum WidgetMetroSystemOption: String, AppEnum {
    case trtc = "TRTC"
    case ntmc = "NTMC"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "捷運系統")
    }

    static var caseDisplayRepresentations: [WidgetMetroSystemOption: DisplayRepresentation] {
        [.trtc: "臺北捷運", .ntmc: "新北捷運"]
    }
}

struct TransitWidgetIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "雙北交通"
    static var description = IntentDescription("公車到站、捷運下一班、YouBike 車數")

    @Parameter(title: "公車路線", default: "307")
    var busRoute: String

    @Parameter(title: "公車站牌（留空顯示最近到站）", default: "")
    var busStopName: String

    @Parameter(title: "公車縣市", default: .taipei)
    var busCity: WidgetCityOption

    @Parameter(title: "捷運站名", default: "台北車站")
    var metroStationName: String

    @Parameter(title: "捷運系統", default: .trtc)
    var metroSystem: WidgetMetroSystemOption

    @Parameter(title: "YouBike 站名關鍵字", default: "臺北車站")
    var bikeKeyword: String

    @Parameter(title: "YouBike 縣市", default: .taipei)
    var bikeCity: WidgetCityOption

    init() {}
}

// MARK: - Timeline

struct TransitEntry: TimelineEntry {
    var date: Date
    var bus: WidgetAPI.BusInfo?
    var metro: WidgetAPI.MetroInfo?
    var bike: WidgetAPI.BikeInfo?
    var busRouteLabel: String
    var metroStationLabel: String
    var bikeKeywordLabel: String
}

struct TransitProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> TransitEntry {
        TransitEntry(date: Date(), bus: nil, metro: nil, bike: nil,
                     busRouteLabel: "307", metroStationLabel: "台北車站",
                     bikeKeywordLabel: "臺北車站")
    }

    func snapshot(for configuration: TransitWidgetIntent,
                  in context: Context) async -> TransitEntry {
        // 預覽也抓真實資料，不放假數字
        await fetchEntry(configuration)
    }

    func timeline(for configuration: TransitWidgetIntent,
                  in context: Context) async -> Timeline<TransitEntry> {
        let entry = await fetchEntry(configuration)
        // 15 分鐘後系統再更新（實際排程由系統決定）
        let next = Date().addingTimeInterval(15 * 60)
        return Timeline(entries: [entry], policy: .after(next))
    }

    /// 每次更新三運具都自己打 API 抓最新資料
    private func fetchEntry(_ configuration: TransitWidgetIntent) async -> TransitEntry {
        async let bus = WidgetAPI.bus(routeName: configuration.busRoute,
                                      stopName: configuration.busStopName,
                                      cityRaw: configuration.busCity.rawValue)
        async let metro = WidgetAPI.metro(stationName: configuration.metroStationName,
                                          systemRaw: configuration.metroSystem.rawValue)
        async let bike = WidgetAPI.bike(keyword: configuration.bikeKeyword,
                                        cityRaw: configuration.bikeCity.rawValue)
        return TransitEntry(
            date: Date(), bus: await bus, metro: await metro, bike: await bike,
            busRouteLabel: configuration.busRoute,
            metroStationLabel: configuration.metroStationName,
            bikeKeywordLabel: configuration.bikeKeyword)
    }
}

// MARK: - 小工具本體

struct TransitWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "TaipeiTransitWidget",
                               intent: TransitWidgetIntent.self,
                               provider: TransitProvider()) { entry in
            TransitWidgetView(entry: entry)
                .containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("雙北交通")
        .description("公車到站、捷運下一班、YouBike 車數，長按編輯可改路線與站名。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryRectangular, .accessoryInline, .accessoryCircular])
    }
}

// MARK: - 畫面（乾淨中性：黑白灰 + 單一主題藍，線色只用小圓點）

struct TransitWidgetView: View {
    var entry: TransitEntry
    @Environment(\.widgetFamily) private var family

    private let accent = Color(red: 0x25 / 255, green: 0x63 / 255, blue: 0xEB / 255)

    var body: some View {
        switch family {
        case .systemSmall:
            smallView
        case .systemMedium:
            mediumView
        case .systemLarge:
            largeView
        case .accessoryRectangular:
            accessoryRectangular
        case .accessoryInline:
            accessoryInline
        case .accessoryCircular:
            accessoryCircular
        default:
            mediumView
        }
    }

    // 小：捷運下一班（抓不到改顯示 YouBike 可借）
    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "tram.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(accent)
                Text(entry.metro.map { "\($0.stationName)站" } ?? entry.metroStationLabel)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
            }
            if let metro = entry.metro, let first = metro.directions.first {
                Text("往\(first.destination)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(first.timeText)
                    .font(.title3.weight(.heavy))
                    .foregroundStyle(first.isArriving ? Color.green : Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if metro.directions.count > 1 {
                    Text("往\(metro.directions[1].destination) \(metro.directions[1].timeText)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if let bike = entry.bike, let first = bike.stations.first {
                Text(first.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("可借 \(first.rent) 輛")
                    .font(.title3.weight(.heavy))
                Text("可還 \(first.returnCount) 位")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("資料暫時無法取得")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("稍後自動更新")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text(updatedText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // 中：通勤總覽三列
    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 10) {
            busRow
            Divider()
            metroRow
            Divider()
            bikeRow
            Spacer(minLength: 0)
            Text(updatedText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // 大：列表版
    private var largeView: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("公車 \(entry.busRouteLabel)", symbol: "bus.fill")
            if let bus = entry.bus {
                ForEach(Array(bus.topStops.enumerated()), id: \.offset) { _, stop in
                    HStack {
                        Text(stop.stopName)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Text(stop.minutesText)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(stop.minutesText == "進站中" ? Color.green : accent)
                    }
                }
            } else {
                unavailableText
            }
            Divider()
            sectionTitle("捷運 \(entry.metro.map { "\($0.stationName)站" } ?? entry.metroStationLabel)",
                         symbol: "tram.fill")
            if let metro = entry.metro {
                ForEach(Array(metro.directions.prefix(3).enumerated()), id: \.offset) { _, direction in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(lineColor(metro.lineID))
                            .frame(width: 8, height: 8)
                        Text("往\(direction.destination)")
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Text(direction.timeText)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(direction.isArriving ? Color.green : Color.primary)
                    }
                }
            } else {
                unavailableText
            }
            Divider()
            sectionTitle("YouBike", symbol: "bicycle")
            if let bike = entry.bike {
                ForEach(Array(bike.stations.enumerated()), id: \.offset) { _, station in
                    HStack {
                        Text(station.name)
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Text("可借 \(station.rent) · 可還 \(station.returnCount)")
                            .font(.subheadline.weight(.bold))
                    }
                }
            } else {
                unavailableText
            }
            Spacer(minLength: 0)
            Text(updatedText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var busRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "bus.fill")
                .font(.body.weight(.bold))
                .foregroundStyle(accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.bus.map { "\($0.routeName) · \($0.stopName)" }
                     ?? "公車 \(entry.busRouteLabel)")
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                Text(entry.bus.map { "往\($0.destination)" } ?? "資料暫時無法取得")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(entry.bus?.minutesText ?? "—")
                .font(.headline.weight(.heavy))
                .foregroundStyle(entry.bus?.minutesText == "進站中" ? Color.green : accent)
        }
    }

    private var metroRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "tram.fill")
                .font(.body.weight(.bold))
                .foregroundStyle(accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.metro.map { "\($0.stationName)站" } ?? entry.metroStationLabel)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                Text(entry.metro?.directions.first.map { "往\($0.destination)" }
                     ?? "資料暫時無法取得")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(entry.metro?.directions.first?.timeText ?? "—")
                .font(.subheadline.weight(.heavy))
                .foregroundStyle(entry.metro?.directions.first?.isArriving == true
                                 ? Color.green : Color.primary)
                .lineLimit(1)
        }
    }

    private var bikeRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "bicycle")
                .font(.body.weight(.bold))
                .foregroundStyle(accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.bike?.stations.first?.name ?? "YouBike \(entry.bikeKeywordLabel)")
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                Text(entry.bike?.stations.first.map { "可還 \($0.returnCount) 位" }
                     ?? "資料暫時無法取得")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(entry.bike?.stations.first.map { "可借 \($0.rent)" } ?? "—")
                .font(.headline.weight(.heavy))
        }
    }

    // 鎖定畫面
    private var accessoryRectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.bus.map { "\($0.routeName) \($0.stopName) \($0.minutesText)" }
                 ?? "公車 \(entry.busRouteLabel) 資料更新中")
                .font(.caption.weight(.bold))
                .lineLimit(1)
            Text(entry.metro?.directions.first.map {
                    "\(entry.metro?.stationName ?? "")站 往\($0.destination) \($0.timeText)"
                 } ?? "捷運資料更新中")
                .font(.caption)
                .lineLimit(1)
            Text(entry.bike?.stations.first.map { "YouBike 可借 \($0.rent) 輛" }
                 ?? "YouBike 資料更新中")
                .font(.caption)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessoryInline: some View {
        Text(entry.metro?.directions.first.map {
                "\(entry.metro?.stationName ?? "")站 往\($0.destination) \($0.timeText)"
             } ?? "雙北交通更新中")
    }

    private var accessoryCircular: some View {
        VStack(spacing: 0) {
            Image(systemName: "bus.fill")
                .font(.caption.weight(.bold))
            Text(entry.bus?.minutesText.replacingOccurrences(of: "約 ", with: "")
                 ?? "—")
                .font(.caption2.weight(.heavy))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private var unavailableText: some View {
        Text("資料暫時無法取得，稍後自動更新")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func sectionTitle(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)
            Text(title)
                .font(.subheadline.weight(.heavy))
                .lineLimit(1)
        }
    }

    private var updatedText: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "HH:mm"
        return "更新於 \(formatter.string(from: entry.date))"
    }

    /// 捷運線色（只用小圓點）
    private func lineColor(_ lineID: String) -> Color {
        switch lineID.uppercased() {
        case "BL": return Color(red: 0x00 / 255, green: 0x70 / 255, blue: 0xBD / 255)
        case "R": return Color(red: 0xE3 / 255, green: 0x00 / 255, blue: 0x2C / 255)
        case "G": return Color(red: 0x00 / 255, green: 0x86 / 255, blue: 0x59 / 255)
        case "O": return Color(red: 0xF8 / 255, green: 0xB6 / 255, blue: 0x1C / 255)
        case "BR": return Color(red: 0xC4 / 255, green: 0x8C / 255, blue: 0x31 / 255)
        case "Y": return Color(red: 0xD9 / 255, green: 0xB8 / 255, blue: 0x00 / 255)
        case "LB": return Color(red: 0x47 / 255, green: 0xC1 / 255, blue: 0xE1 / 255)
        default: return Color.gray
        }
    }
}

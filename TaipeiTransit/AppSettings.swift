import Foundation
import SwiftUI

/// 全 App 設定鍵名集中管理。所有設定都用 @AppStorage / UserDefaults 持久化，
/// 各頁面真的讀取套用（不要假開關）。
enum SettingsKeys {
    static let appearanceMode = "appearanceMode"
    static let accentTheme = "accentTheme"
    static let defaultTab = "defaultTab"
    static let homeShowPins = "homeShowPins"
    static let homeShowMetro = "homeShowMetro"
    static let homeShowBike = "homeShowBike"
    static let homeShowAlerts = "homeShowAlerts"
    static let refreshIntervalSeconds = "refreshIntervalSeconds"
    static let nearbyRadiusMeters = "nearbyRadiusMeters"
    static let bikeLowThreshold = "bikeLowThreshold"
    static let etaDisplayMode = "etaDisplayMode"
    static let metroNextCount = "metroNextCount"
    static let liveActivityEnabled = "liveActivityEnabled"
    static let liveActivityAutoEnd = "liveActivityAutoEnd"

    static let all: [String] = [
        appearanceMode, accentTheme, defaultTab,
        homeShowPins, homeShowMetro, homeShowBike, homeShowAlerts,
        refreshIntervalSeconds, nearbyRadiusMeters, bikeLowThreshold,
        etaDisplayMode, metroNextCount,
        liveActivityEnabled, liveActivityAutoEnd
    ]

    /// 註冊預設值，讓非 View 的程式（Live Activity 管理等）讀 UserDefaults 也正確。
    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            appearanceMode: AppearanceMode.system.rawValue,
            accentTheme: AccentTheme.blue.rawValue,
            defaultTab: AppTab.home.rawValue,
            homeShowPins: true,
            homeShowMetro: true,
            homeShowBike: true,
            homeShowAlerts: true,
            refreshIntervalSeconds: 15,
            nearbyRadiusMeters: 500,
            bikeLowThreshold: 2,
            etaDisplayMode: ETADisplayMode.minutes.rawValue,
            metroNextCount: 3,
            liveActivityEnabled: true,
            liveActivityAutoEnd: true
        ])
    }

    static func resetAll() {
        for key in all {
            UserDefaults.standard.removeObject(forKey: key)
        }
        registerDefaults()
    }
}

/// 主題色：只給耐看的克制選項，不做奇怪顏色。
enum AccentTheme: String, CaseIterable, Identifiable {
    case blue
    case teal
    case graphite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .blue: return "藍"
        case .teal: return "青"
        case .graphite: return "石墨"
        }
    }

    /// 淺色模式主色
    var lightAccent: Color {
        switch self {
        case .blue: return Color(hex: 0x2563EB)
        case .teal: return Color(hex: 0x0F766E)
        case .graphite: return Color(hex: 0x374151)
        }
    }

    /// 深色模式主色（提亮確保可讀，但不螢光）
    var darkAccent: Color {
        switch self {
        case .blue: return Color(hex: 0x6EA8FF)
        case .teal: return Color(hex: 0x45B8AC)
        case .graphite: return Color(hex: 0xC7CDD6)
        }
    }

    /// 按鈕 / 徽章底色（白字可讀）
    var deepAccent: Color {
        switch self {
        case .blue: return Color(hex: 0x1D4ED8)
        case .teal: return Color(hex: 0x115E59)
        case .graphite: return Color(hex: 0x1F2937)
        }
    }

    var lightSoft: Color {
        switch self {
        case .blue: return Color(hex: 0xDBEAFE)
        case .teal: return Color(hex: 0xCCFBF1)
        case .graphite: return Color(hex: 0xE5E7EB)
        }
    }

    var darkSoft: Color {
        switch self {
        case .blue: return Color(hex: 0x1B3157)
        case .teal: return Color(hex: 0x123B38)
        case .graphite: return Color(hex: 0x2A2E35)
        }
    }

    /// Live Activity / 小工具用的 hex 字串
    var hexString: String {
        switch self {
        case .blue: return "#2563EB"
        case .teal: return "#0F766E"
        case .graphite: return "#374151"
        }
    }
}

enum AppTab: String, CaseIterable, Identifiable {
    case home
    case bus
    case metro
    case bike
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "首頁"
        case .bus: return "公車"
        case .metro: return "捷運"
        case .bike: return "YouBike"
        case .settings: return "設定"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .bus: return "bus.fill"
        case .metro: return "tram.fill"
        case .bike: return "bicycle"
        case .settings: return "gearshape.fill"
        }
    }
}

/// 公車 ETA 顯示方式
enum ETADisplayMode: String, CaseIterable, Identifiable {
    case minutes
    case clock

    var id: String { rawValue }

    var title: String {
        switch self {
        case .minutes: return "幾分鐘後"
        case .clock: return "到站時刻"
        }
    }
}

/// 自動更新迴圈：interval 秒打一次；0 = 關閉（不打 API，改設定後由 .task(id:) 重啟）。
/// 即時資料每次都真的打 API，不拿舊快取假裝最新。
func refreshLoop(intervalSeconds: Int, action: () async -> Void) async {
    guard intervalSeconds > 0 else { return }
    while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: UInt64(intervalSeconds) * 1_000_000_000)
        if Task.isCancelled { break }
        await action()
    }
}

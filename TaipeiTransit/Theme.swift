import SwiftUI

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark
    case oled

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟隨系統"
        case .light: return "淺色"
        case .dark: return "深色"
        case .oled: return "OLED 純黑"
        }
    }

    var detail: String {
        switch self {
        case .system: return "依 iPhone 的外觀設定自動切換"
        case .light: return "白底淺灰卡片，乾淨清楚"
        case .dark: return "深灰卡片，夜間柔和不刺眼"
        case .oled: return "背景純黑 #000000 省電，卡片深色邊框"
        }
    }

    var symbol: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        case .oled: return "moon.stars.fill"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark, .oled: return .dark
        }
    }
}

extension Color {
    /// 以 0xRRGGBB 建立顏色
    init(hex: UInt) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    /// 以 "#RRGGBB" 建立顏色（捷運官方線色用）；解析失敗回灰色
    init(hexString: String?) {
        guard let raw = hexString?.trimmingCharacters(in: .whitespaces),
              raw.count == 7, raw.hasPrefix("#"),
              let value = UInt(raw.dropFirst(), radix: 16) else {
            self = Color(hex: 0x6B7280)
            return
        }
        self.init(hex: value)
    }
}

/// 依外觀模式 + 主題色計算的色票。
/// 設計原則（Chang 要求）：乾淨中性、黑白灰階為主、單一克制主題色，
/// 不要奇怪顏色、不要彩虹漸層、不要每張卡片不同色。
/// 捷運官方線色只出現在小圓點／小徽章，不進色票大面積鋪色。
struct Palette {
    var background: Color
    var card: Color
    var cardElevated: Color
    var chip: Color
    var primaryText: Color
    var secondaryText: Color
    var border: Color
    var accent: Color
    var accentDeep: Color
    var accentSoft: Color
    var warning: Color
    var warningSoft: Color
    var isOLED: Bool
    var isDark: Bool

    /// 徽章／按鈕底色：單一主題色實色，不做漸層
    var brandGradient: LinearGradient {
        LinearGradient(colors: [accentDeep, accentDeep],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var accentGradient: LinearGradient { brandGradient }

    static func make(mode: AppearanceMode, colorScheme: ColorScheme,
                     accentTheme: AccentTheme = .blue) -> Palette {
        switch mode {
        case .oled:
            return Palette(
                background: .black,
                card: Color(hex: 0x0D0E10),
                cardElevated: Color(hex: 0x14161A),
                chip: Color(hex: 0x1B1E23),
                primaryText: .white,
                secondaryText: Color(hex: 0x9AA1AD),
                border: Color(hex: 0x262A31),
                accent: accentTheme.darkAccent,
                accentDeep: accentTheme.deepAccent,
                accentSoft: accentTheme.darkSoft,
                warning: Color(hex: 0xE8A04C),
                warningSoft: Color(hex: 0x2A1F0E),
                isOLED: true,
                isDark: true
            )
        case .dark:
            return Palette(
                background: Color(hex: 0x101114),
                card: Color(hex: 0x1A1C20),
                cardElevated: Color(hex: 0x21242A),
                chip: Color(hex: 0x262A31),
                primaryText: .white,
                secondaryText: Color(hex: 0xA1A7B3),
                border: Color(hex: 0x2E333B),
                accent: accentTheme.darkAccent,
                accentDeep: accentTheme.deepAccent,
                accentSoft: accentTheme.darkSoft,
                warning: Color(hex: 0xE8A04C),
                warningSoft: Color(hex: 0x33260F),
                isOLED: false,
                isDark: true
            )
        case .light:
            return Palette(
                background: Color(hex: 0xF5F6F8),
                card: .white,
                cardElevated: .white,
                chip: Color(hex: 0xECEEF1),
                primaryText: Color(hex: 0x16181D),
                secondaryText: Color(hex: 0x6B7280),
                border: Color(hex: 0xE2E5EA),
                accent: accentTheme.lightAccent,
                accentDeep: accentTheme.deepAccent,
                accentSoft: accentTheme.lightSoft,
                warning: Color(hex: 0xB45309),
                warningSoft: Color(hex: 0xFEF3E2),
                isOLED: false,
                isDark: false
            )
        case .system:
            return make(mode: colorScheme == .dark ? .dark : .light,
                        colorScheme: colorScheme, accentTheme: accentTheme)
        }
    }
}

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = Palette.make(mode: .system, colorScheme: .light)
}

extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

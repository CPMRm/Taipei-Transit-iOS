import SwiftUI

// MARK: - 卡片表面

/// 統一卡片外觀：圓角、邊框，淺色模式加柔和陰影，
/// 深色／OLED 靠卡片底色與邊框建立層次（OLED 卡片為極深灰，非全黑融底）。
struct CardSurface: ViewModifier {
    let palette: Palette
    var cornerRadius: CGFloat = 18
    var elevated: Bool = false

    func body(content: Content) -> some View {
        content.glassCard(palette, cornerRadius: cornerRadius, elevated: elevated)
    }
}

extension View {
    func cardSurface(_ palette: Palette, cornerRadius: CGFloat = 18, elevated: Bool = false) -> some View {
        modifier(CardSurface(palette: palette, cornerRadius: cornerRadius, elevated: elevated))
    }

    /// 舊名相容（v1 的 cardStyle）
    func cardStyle(_ palette: Palette) -> some View {
        cardSurface(palette)
    }
}

// MARK: - Liquid Glass 玻璃表面

/// 統一玻璃外觀（v3）：iOS 26 用真正的 Liquid Glass（.glassEffect），
/// 舊系統 fallback 毛玻璃材質＋邊框，OLED 純黑模式改深色邊框卡（不發光、省電）。
/// 呼叫端只用 glassCard / glassPill，不散落 availability 判斷。
struct GlassSurface: ViewModifier {
    let palette: Palette
    var cornerRadius: CGFloat = 18
    var elevated: Bool = false
    /// 有 tint 時玻璃帶主題色（選中狀態用），文字改白字
    var tint: Color? = nil
    var interactive: Bool = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if palette.isOLED {
            content
                .background(tint ?? (elevated ? palette.cardElevated : palette.card))
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(tint == nil ? palette.border : Color.white.opacity(0.25),
                                lineWidth: 1)
                )
        } else if #available(iOS 26, *) {
            // glassEffect 套在 layout/appearance 之後（呼叫端已先 padding/frame）
            if let tint {
                content.glassEffect(.regular.tint(tint).interactive(),
                                    in: .rect(cornerRadius: cornerRadius))
            } else if interactive {
                content.glassEffect(.regular.interactive(),
                                    in: .rect(cornerRadius: cornerRadius))
            } else {
                content.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            content
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                    if let tint {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(tint.opacity(0.55))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(Color.white.opacity(palette.isDark ? 0.22 : 0.65), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(palette.isDark ? 0.25 : 0.08),
                        radius: 12, x: 0, y: 5)
        }
    }
}

extension View {
    func glassCard(_ palette: Palette, cornerRadius: CGFloat = 18,
                   elevated: Bool = false, tint: Color? = nil,
                   interactive: Bool = false) -> some View {
        modifier(GlassSurface(palette: palette, cornerRadius: cornerRadius,
                              elevated: elevated, tint: tint, interactive: interactive))
    }

    /// 膠囊玻璃（按鈕 / segmented / 浮動控制鈕用）
    func glassPill(_ palette: Palette, tint: Color? = nil) -> some View {
        modifier(GlassSurface(palette: palette, cornerRadius: 999,
                              tint: tint, interactive: true))
    }
}

// MARK: - 環境背景（讓玻璃有東西折射）

/// 有色彩的漸層＋柔和光暈背景。淺色是淺藍白、深色是深藍到青藍；
/// OLED 純黑模式維持純黑，不放光暈。
struct AmbientBackground: View {
    let palette: Palette

    var body: some View {
        ZStack {
            palette.background
            if !palette.isOLED {
                // 頂部一層非常淡的主題色光暈，讓玻璃有東西折射；不做彩色漸層
                Circle()
                    .fill(palette.accent.opacity(palette.isDark ? 0.10 : 0.07))
                    .frame(width: 420, height: 420)
                    .blur(radius: 110)
                    .offset(x: 0, y: -320)
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - 路線號徽章

/// 路線號放在品牌藍漸層圓角徽章裡，白字粗體，與網站版標籤同一語言。
struct RouteBadge: View {
    let name: String
    let palette: Palette
    var large: Bool = false

    var body: some View {
        Text(name)
            .font(large ? .title2.weight(.heavy) : .headline.weight(.heavy))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, large ? 14 : 10)
            .padding(.vertical, large ? 10 : 7)
            .frame(minWidth: large ? 84 : 62)
            .background(palette.brandGradient)
            .clipShape(RoundedRectangle(cornerRadius: large ? 14 : 11, style: .continuous))
            .accessibilityLabel("路線 \(name)")
    }
}

// MARK: - ETA 膠囊標籤

/// ETA 狀態色階：進站中綠、3 分內橘紅、一般藍、未發車紫、無車灰。
/// 由 displayText 推導，首頁通勤卡片與路線頁站牌列共用，靠右成整齊一欄。
struct ETAPill: View {
    let text: String
    let palette: Palette
    /// 放在藍色漸層卡片上時，灰階狀態改用半透明白底維持可讀性
    var onGradient: Bool = false

    private enum Tone {
        case arriving, urgent, normal, pending, inactive
    }

    private var tone: Tone {
        if text.contains("進站中") { return .arriving }
        if text.contains("尚未發車") { return .pending }
        if text.contains("末班") || text.contains("未營運")
            || text.contains("不停靠") || text == "—" || text.contains("失敗") {
            return .inactive
        }
        if let minutes = Self.minutes(in: text), minutes <= 3 { return .urgent }
        return .normal
    }

    private static func minutes(in text: String) -> Int? {
        let digits = text.filter { $0.isNumber }
        return digits.isEmpty ? nil : Int(digits)
    }

    private var background: Color {
        switch tone {
        case .arriving: return Color(hex: 0x16A34A)
        case .urgent: return Color(hex: 0xD97706)
        case .normal: return onGradient ? Color.white.opacity(0.22) : palette.accentSoft
        case .pending: return onGradient ? Color.white.opacity(0.22) : palette.chip
        case .inactive: return onGradient ? Color.white.opacity(0.18) : palette.chip
        }
    }

    private var foreground: Color {
        switch tone {
        case .arriving, .urgent: return .white
        case .normal: return onGradient ? .white : palette.accent
        case .pending: return onGradient ? .white : palette.secondaryText
        case .inactive: return onGradient ? Color.white.opacity(0.85) : palette.secondaryText
        }
    }

    private var icon: String? {
        switch tone {
        case .arriving: return "bus.fill"
        case .urgent: return "timer"
        case .normal, .pending, .inactive: return nil
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.caption2.weight(.bold))
            }
            Text(text)
                .font(.subheadline.weight(.bold))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minWidth: 78)
        .background(background)
        .clipShape(Capsule())
    }
}

// MARK: - 區塊標題 / 小標籤

struct SectionHeader: View {
    let title: String
    var systemImage: String? = nil
    var trailing: String? = nil
    let palette: Palette

    var body: some View {
        HStack(spacing: 7) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.accent)
            }
            Text(title)
                .font(.headline.weight(.bold))
                .foregroundStyle(palette.primaryText)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
            }
        }
        .padding(.horizontal, 4)
    }
}

struct CityTag: View {
    let city: City
    let palette: Palette
    /// 跨市合併站牌顯示「雙北」
    var labelOverride: String?

    var body: some View {
        Text(labelOverride ?? city.displayName)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(palette.accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(palette.accentSoft)
            .clipShape(Capsule())
    }
}

// MARK: - 收藏星號（獨立按鈕，避免巢狀在 NavigationLink 裡點不到）

struct FavoriteStarButton: View {
    let summary: RouteSummary
    let palette: Palette
    @EnvironmentObject private var store: UserStore

    var body: some View {
        let isFavorite = store.isFavorite(summary)
        Button {
            store.toggleFavorite(summary)
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.body.weight(.semibold))
                .foregroundStyle(isFavorite ? Color(hex: 0xD97706) : palette.secondaryText)
                .frame(width: 44, height: 44)
                .background(isFavorite ? Color(hex: 0xD97706).opacity(palette.isDark ? 0.18 : 0.14)
                                       : palette.chip.opacity(0.6))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFavorite ? "取消收藏 \(summary.routeName)" : "收藏 \(summary.routeName)")
    }
}

// MARK: - 空狀態提示卡 / 警示卡

struct EmptyHintCard: View {
    let systemImage: String
    let title: String
    let message: String
    let palette: Palette

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(palette.accent)
                .frame(width: 48, height: 48)
                .background(palette.accentSoft)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.primaryText)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(palette)
    }
}

struct WarningCard: View {
    let systemImage: String
    let title: String?
    let message: String
    let palette: Palette

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.bold))
                .foregroundStyle(palette.warning)
                .frame(width: 38, height: 38)
                .background(palette.warning.opacity(palette.isDark ? 0.18 : 0.14))
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.primaryText)
                }
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.warningSoft)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(palette.warning.opacity(0.45), lineWidth: 1)
        )
    }
}

// MARK: - 捷運線色小徽章（官方線色只用小圓點 + 線名，不大面積鋪色）

struct MetroLineBadge: View {
    let lineID: String
    let lineName: String
    let colorHex: String?
    let palette: Palette

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Color(hexString: colorHex))
                .frame(width: 10, height: 10)
            Text(lineName.isEmpty ? lineID : lineName)
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(palette.chip)
        .clipShape(Capsule())
        .accessibilityLabel(lineName.isEmpty ? lineID : lineName)
    }
}

/// 定位未授權提示卡（首頁／附近區塊共用）：清楚說明 + 開啟按鈕，不空白、不假資料
struct LocationPromptCard: View {
    let message: String
    let palette: Palette
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "location.slash.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(palette.accent)
                .frame(width: 48, height: 48)
                .background(palette.accentSoft)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text("開啟定位看附近資訊")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(palette.primaryText)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("開啟", action: onOpenSettings)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(palette.accentDeep)
                .clipShape(Capsule())
        }
        .padding(16)
        .glassCard(palette, cornerRadius: 20)
    }
}

/// 錯誤 + 重試卡（API 忙碌／失敗共用，不要靜默空白）
struct RetryErrorCard: View {
    let message: String
    let palette: Palette
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.footnote)
                .foregroundStyle(palette.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("重試", action: onRetry)
                .font(.footnote.weight(.bold))
                .foregroundStyle(palette.accent)
                .frame(minWidth: 44, minHeight: 44)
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
}

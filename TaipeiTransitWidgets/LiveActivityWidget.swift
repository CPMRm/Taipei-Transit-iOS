import WidgetKit
import SwiftUI
import ActivityKit

/// Live Activity 呈現：鎖定畫面 + 動態島 compact / minimal / expanded。
/// 乾淨中性：黑白灰為主，線色／主題色只用小圓點。
/// 倒數用系統 timer 本地進行（無推播，背景不假裝即時刷新）。
struct TransitLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransitActivityAttributes.self) { context in
            lockScreenView(context: context)
                .widgetURL(deepLink(context: context))
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(Color.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color(hexString: context.attributes.colorHex))
                            .frame(width: 9, height: 9)
                        Text(context.attributes.title)
                            .font(.headline.weight(.heavy))
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    countdownText(context: context)
                        .font(.headline.weight(.heavy).monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.subtitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text("\(context.state.statusText) · 更新於 \(timeText(context.state.updatedAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: context.attributes.kind == "metro" ? "tram.fill" : "bus.fill")
                    .font(.caption.weight(.bold))
            } compactTrailing: {
                countdownText(context: context)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .frame(maxWidth: 52)
            } minimal: {
                Image(systemName: context.attributes.kind == "metro" ? "tram.fill" : "bus.fill")
                    .font(.caption.weight(.bold))
            }
            .keylineTint(Color(hexString: context.attributes.colorHex))
            .widgetURL(deepLink(context: context))
        }
    }

    private func deepLink(
        context: ActivityViewContext<TransitActivityAttributes>) -> URL? {
        context.attributes.deepLinkURL.flatMap(URL.init(string:))
    }

    private func lockScreenView(
        context: ActivityViewContext<TransitActivityAttributes>) -> some View {
        HStack(spacing: 14) {
            Image(systemName: context.attributes.kind == "metro" ? "tram.fill" : "bus.fill")
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(Color.white.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(hexString: context.attributes.colorHex))
                        .frame(width: 9, height: 9)
                    Text(context.attributes.title)
                        .font(.headline.weight(.heavy))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text(context.attributes.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.85))
                    .lineLimit(1)
                Text("更新於 \(timeText(context.state.updatedAt)) · 回到 App 更新最新時間")
                    .font(.caption2)
                    .foregroundStyle(Color.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                countdownText(context: context)
                    .font(.title3.weight(.heavy).monospacedDigit())
                    .foregroundStyle(.white)
                Text(context.state.statusText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private func countdownText(
        context: ActivityViewContext<TransitActivityAttributes>) -> some View {
        if context.state.statusText == "已到站"
            || context.state.arrivalDate <= Date() {
            Text("已到站")
        } else {
            Text(timerInterval: Date()...context.state.arrivalDate,
                 countsDown: true)
                .multilineTextAlignment(.trailing)
        }
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

extension Color {
    /// "#RRGGBB" 解析（extension 內自備，不依賴主 App Theme）
    init(hexString: String) {
        let raw = hexString.trimmingCharacters(in: .whitespaces)
        guard raw.count == 7, raw.hasPrefix("#"),
              let value = UInt(raw.dropFirst(), radix: 16) else {
            self = .gray
            return
        }
        self.init(red: Double((value >> 16) & 0xFF) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }
}

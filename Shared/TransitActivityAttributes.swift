import Foundation
import ActivityKit

/// Live Activity（動態島／鎖定畫面）共用定義：主 App 與 Widget Extension 都編譯這支檔案。
///
/// 限制老實說：沒有 APNs 推播伺服器，App 在背景無法持續更新 ETA。
/// 倒數用系統 timer（Text(timerInterval:)）本地倒數到預估到站時間；
/// App 回到前景時重新抓 API 更新到站時間；到站後顯示「已到站」並依設定自動結束。
struct TransitActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// 預估到站時間（倒數目標）
        var arrivalDate: Date
        /// 狀態文字，例「往南港展覽館」「已到站」
        var statusText: String
        /// 資料更新時間（顯示「更新於 HH:mm」，不假裝背景即時刷新）
        var updatedAt: Date
    }

    /// "bus" 或 "metro"
    var kind: String
    /// 主標題：公車路線名／捷運站名
    var title: String
    /// 副標題：往終點 · 站牌名
    var subtitle: String
    /// 線色／主題色 hex（只用小圓點小面積）
    var colorHex: String
    /// 點動態島／鎖定畫面後要開啟的 App 內頁面（taipeitransit://...）
    var deepLinkURL: String? = nil
}

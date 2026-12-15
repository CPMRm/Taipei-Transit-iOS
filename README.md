# 雙北交通 TaipeiTransit

原生 SwiftUI iOS App：公車 + 捷運 + YouBike 整合查詢，含桌面小工具與動態島（Live Activity）。
以既有「雙北公車」App 為基礎擴充，資料經既有兩個 Cloudflare Worker 取得：

- 公車：`bus-api-tw`（`https://bus-api-tw.rmcpmstore.workers.dev/api/bus`）
- 捷運 / YouBike：`metro-bike-api-tw`（`https://metro-bike-api-tw.rmcpmstore.workers.dev/api`）

## 功能

- **首頁**：通勤卡片（公車 ETA）、附近捷運站下一班、附近 YouBike 車數、公車＋捷運營運通告、三運具快速入口
- **公車**：Route 輕量搜尋（跳蛙內建名單、分類 chips、關鍵字正規化）、路線頁（站序、即時車輛地圖、末班提醒）、附近站牌（跨市合併、方向寫往終點）、站牌看板、收藏／最近查詢／通勤卡釘選
- **捷運**：北捷＋新北捷運站名本機搜尋（轉乘站合併）、路線與站序、站頁下一班三層來源標示（LiveBoard 進站中 → 時刻表推導 → 班距推估）、首末班、出站附近 YouBike、收藏
- **YouBike**：附近站點（距離排序）、站名／地址本機搜尋、即時可借／可還／電輔、沒車滿站狀態、收藏、站點詳情與最近捷運站
- **設定**：外觀（系統／淺色／深色／OLED）、主題色（藍／青／石墨）、預設分頁、首頁區塊開關、自動更新間隔、附近半徑、低車量門檻、ETA 顯示方式、捷運顯示班數、動態島開關、收藏／快取管理、API 健康檢查、還原設定（每個設定都真的生效）
- **動態島 / Live Activity**：公車到站與捷運下一班倒數（通勤卡長按、路線頁站牌旁、捷運站頁方向卡啟動）。啟動時先抓最新 ETA，倒數以系統 timer 本地進行，App 回前景重新抓 API 更新；無推播伺服器，背景不即時刷新
- **桌面小工具**：小（捷運下一班）／中（通勤總覽）／大（列表）＋鎖定畫面 accessory。長按編輯可填公車路線與站牌、捷運站名、YouBike 站名關鍵字（有預設值，放上去就有資料）；每次 timeline 更新小工具自己打 API，不需 App Group

## 資料原則

- 即時資料（ETA、下一班、車數、通告）每次顯示／刷新直接打 API，不拿舊快取假裝最新；抓不到顯示錯誤＋重試
- 靜態資料（站名清單、路線、站序、時刻表）快取並設 TTL；站名清單存本機，搜尋在本機即時比對、不逐字打 API，搜尋穩定不撞限流；清單過期更新失敗時先用舊清單並標示
- 429 / 5xx 指數退避重試，請求節制避免撞 TDX 限流
- 捷運沒有開放即時 GPS：下一班依時刻表推導，UI 逐項標示來源

## 設計

乾淨中性配色：白／淺灰底、深色黑／深灰、黑白灰階文字、單一克制主題色；捷運官方線色只出現在小圓點／小徽章。不用彩虹漸層與高飽和撞色。iOS 26 Liquid Glass，舊系統毛玻璃 fallback，OLED 純黑模式深色邊框卡。

## 建置

XcodeGen 產生專案，GitHub Actions（macos-15 + Xcode 26）archive 不簽名，產出 `TaipeiTransit-unsigned.ipa` artifact，自行以證書簽名安裝。

- 主 App bundle id：`com.cpmrm.TaipeiTransit`
- Widget Extension bundle id：`com.cpmrm.TaipeiTransit.Widgets`
- 不使用 App Group entitlement，避免描述檔不含該 entitlement 時簽名／安裝失敗；小工具靠 Intent 參數 + 直接抓 API
- 部署目標 iOS 17.0，版本 1.0 (1)

本機產生專案：

```sh
brew install xcodegen
xcodegen generate
open TaipeiTransit.xcodeproj
```

## 已知限制

- Live Activity 無 APNs 推播：背景倒數靠本地 timer，ETA 變化要回 App 才更新；到站後依設定自動結束
- 捷運通告端點若 Worker 未部署 Alert 資源會回 404，App 會顯示通告暫時無法取得，不影響其他功能
- 小工具更新頻率由系統排程決定（約 15 分鐘），不是即時秒級更新

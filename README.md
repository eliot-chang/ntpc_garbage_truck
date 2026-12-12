# 雙北垃圾車時刻表

> 整合台北市與新北市開放資料的 Flutter Android App——為了解決「政府網站難用、市區路線交錯看不清、跨市要切兩個 App」的日常痛點而設計。

---

## 為什麼做這個 App？

雙北生活圈的人常面臨三個很實際的倒垃圾困擾：
1. **資料割裂**：台北市與新北市的開放資料格式完全不同（新北有即時 GPS 與星期欄位、台北無即時 GPS），住在跨市邊界（如板橋／萬華、永和／中正）常常得裝兩套工具。
2. **路線過密、滑動易迷失**：都會區 1 公里內常交錯 5～8 條清運路線，傳統地圖把所有點全畫出來，不只遮住路名，一滑動路線顏色又跳動，根本認不出自己要追哪台車。
3. **離線與速度問題**：政府 API 偶爾受限或逾時，每次開 App 重新拉 3 萬筆資料既慢又耗流量。

這個專案的目標不只是把資料畫上地圖，而是打造一支**冷啟動秒開、單手好操作、視覺無障礙友善、且輕量（18 MB）**的日常工具。

---

## 畫面預覽

| 新北市（即時 GPS 總覽） | 台北市（切換區域飛轉） | 站點詳情與週排程 | 單線降噪鎖定模式 |
| :--: | :--: | :--: | :--: |
| <img src="docs/screenshots/ntpc-map.jpg" width="210"/> | <img src="docs/screenshots/taipei-map.jpg" width="210"/> | <img src="docs/screenshots/stop-detail.jpg" width="210"/> | <img src="docs/screenshots/focus-mode.jpg" width="210"/> |
| 精簡雙排篩選卡、固定路線配色、左下顯示即時 GPS 更新狀態 | 切換縣市／行政區自動飛轉地圖，誠實標示「時刻表推估」 | 點站點查看停留備註、週一至日排程、距離幾站與一鍵降噪 | 鎖定單一路線後任意拖曳不冒出干擾路線，完整沿線追蹤 |

---

## 核心功能與使用體驗

- **雙北無縫整合**：內建新北（~26,700 站）與台北（~4,000 站）完整資料，依 GPS 或地圖位置自動判斷城市，也可透過上方縣市／行政區選單一鍵飛轉。
- **固定路線配色 ＋ 單線降噪鎖定**：每條路線依 ID 綁定固定色（移動地圖不跳色）；點選「**只看此路線（降噪）**」或從「**我的最愛**」跳轉後，會鎖定顯示該路線全線站點，拖曳地圖不會再跳出其他干擾路線。
- **我的最愛與到站提醒**：收藏常用站點後自動計算倒數時間／下個收運日，點擊卡片直接跳轉地圖並進入降噪模式；支援自訂「車輛前 1～10 站」本地推播通知，移除最愛附 Undo 復原。
- **誠實的狀態回饋**：明確區分「**即時 GPS（新北）**」與「**時刻表推估（台北）**」，左下膠囊即時顯示更新秒數並支援一鍵手動刷新。
- **Material Design 3 ＋ 無障礙設計**：
  - 支援 **系統／淺色／深色** 三段主題與 Google Maps 深色樣式，深色模式下路線色自動提亮維持 WCAG AA 對比度。
  - 紅綠色覺友善：服務類別採「圖示＋文字」（垃圾／回收／廚餘），搭配單線降噪與固定色減少辨識負擔。
  - 篩選控制項採 44dp+ 合規觸控目標與大字體友善排版。

---

## 設計與工程規劃亮點

這份專案在效能、體積與架構上做過多輪取捨與實測優化：

| 面向 | 遭遇的問題 | 設計決策 | 實測成果 |
| :--- | :--- | :--- | :--- |
| **地圖渲染與查詢效能** | 3 萬筆站點逐筆計算距離，拖曳卡頓 > 2s；每兩站建一條 `Polyline` 塞爆原生層 | 自建 Grid `SpatialIndex`（免 `sqrt` 平面近似）＋預建 `O(1)` 路線索引＋合併連續同狀態折線＋`IndexedStack` 保留地圖狀態 | 拖曳回饋 **< 100ms**；原生 `Polyline` 數降 **~90%**；切 Tab 秒回地圖 |
| **App 體積與快取瘦身** | 未分架構 APK 49 MB；SQLite 存未壓縮 JSON 膨脹至 25 MB | `--split-per-abi --obfuscate`、R8 資源／語系縮減、WebP 圖示；SQLite 升級精簡 bitmask + Isolate `gzip` BLOB 並自動 `VACUUM` | `arm64` Release APK **18.1 MB**；本地快取 **25 MB → 0.56 MB（-97.7%）** |
| **跨市邊界判定** | 單純用經緯度矩形切分，會把板橋新埔站誤判為萬華 | 同時對雙市 `SpatialIndex` 執行 `findNearest()` 比較最近站點距離 | 跨橋邊界切換準確，無硬編碼地理多邊形維護成本 |
| **離線韌性與流暢度** | 政府開放資料 API 有 WAF 或偶發逾時；主執行緒解析 4 MB CSV 會掉幀 | 採 **SQLite 壓縮快取 → 內建 Asset → 線上 API** 三層降級；CSV 與 gzip 解析全移至背景 Isolate | 飛航模式完整可用，冷啟動與背景刷新不阻塞 UI |

---

## 快速開始（下載安裝或自行建置）

### 方式一：從原始碼建置安裝到 Android 手機

**前置需求**：Flutter 3.41+、Android SDK（API 21+）、Google Maps API Key（[申請指南](https://developers.google.com/maps/documentation/android-sdk/get-api-key)）。

```bash
# 1. Clone 專案並建立本機設定檔（已 .gitignore，不會外洩金鑰）
git clone https://github.com/eliot-chang/ntpc_garbage_truck.git
cd ntpc_garbage_truck
cp android/local.properties.example android/local.properties
# 編輯 android/local.properties 填入 MAPS_API_KEY=...

# 2. 安裝依賴並打包輕量單架構 Release APK（約 18 MB）
flutter pub get
flutter build apk --release --split-per-abi --obfuscate --split-debug-info=build/debug-info

# 3. 安裝至實機（現代 Android 手機適用 arm64-v8a）
adb install -r build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

> **安全建議**：請於 Google Cloud Console 將 API Key 限制為「Android 應用程式（`com.ntpc.ntpc_garbage_truck` + 你的簽章 SHA-1）」並僅勾選 **Maps SDK for Android**。

### 方式二：如何延伸擴充（例如新增其他縣市）

本專案已將「資料來源」與「地圖／空間索引／UI」解耦，擴充新縣市只需 3 步：
1. 在 `lib/services/` 新增該縣市 Service，將開放資料轉換為統一的 `RouteStop` 模型（支援 CSV / JSON）。
2. 在 `CitySource` 與 `GarbageDataService` 註冊新來源，並將離線快照放入 `assets/`。
3. 在 `HomePage` 掛上新的 `SpatialIndex` 與 `stopsByLine` 索引，其餘的自動跨市切換、固定配色、單線降噪與最愛通知皆會自動繼承。

---

## 資料來源與已知限制

- **新北市**：[新北市政府資料開放平臺](https://data.ntpc.gov.tw/)（含即時車輛 GPS 與星期排程）
- **台北市**：[臺北市政府資料大平臺](https://data.taipei/)（官方無即時 GPS，App 依時刻表推估並於介面明確標註；無星期欄位故預設週一至週六）
- **平台支援**：目前專注於 Android（iOS 尚未設定 Maps API Key 與權限設定）

---

## License

MIT — 歡迎下載自用、Fork 擴充至其他縣市，或發 Issue／PR 交流。

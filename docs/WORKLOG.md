# 工作记录（下次从这里接着做）

最后更新：2026-12-04

## 现在的系统

```
ESP32-S3（队友的固件 esp32_file/）
  │ 蓝牙 LE（docs/ble_protocol.md）
  ▼
iPhone App（app/NavAid）
  ├─ 视频：160×120 RGB565 → YOLO26s（手机上）→ obstacles 发回 ESP32
  ├─ 导航：iPhone 直接调用 Google Places + Routes（默认，"本机模式"）
  │        或者转发给云端 server/app.py（设置里切换，"云端模式"，备用）
  └─ 路线语音：iOS 合成语音 → 8 kHz PCM → SPEAKER 特征发给 ESP32，同时在 iPhone 上播放
```

决定（2026-12-04）：不要云端服务器，iPhone 直接调用 Google（方案 B）。密钥填在 App 的设置里，只存在手机上。导航文字用中文（zh-CN），手机系统是英文也一样。

## 已完成

| 日期 | 内容 | 主要文件 |
|---|---|---|
| 12-03 | 接收队友的新视频（VIDEO 特征，RGB565），旧的 JPEG 代码移到 `app/legacy/` | BLEProtocol.swift（VideoFramer、RGB565）、Bridge.swift |
| 12-04 | 路线语音：概况、每一步、转弯前 20 米提醒、到达；发给 ESP32 扬声器，也可以在 iPhone 上播放 | RouteAnnouncer.swift、SpeechEngine.swift、BLEManager.swift（sendSpeaker）、BLEProtocol.swift（SpeakerStream） |
| 12-04 | 模块 1：iPhone 本机导航（移植自 route_progress.py、nav_server.py、device.py） | NavigationCore.swift、GoogleMaps.swift、LocalNavigator.swift |
| 12-04 | 清理（A 组）+ 模拟 ESP32 移到 `app/legacy/simulation/`：只在真 ESP32 + 真 iPhone 上运行 | 见下面「已清理」 |

## 测试结果（2026-12-04）

- 视频组帧：7/7（用固件的 send_video_chunk 生成的包）
- 语音分包和解析：21/21
- 本机导航：37/37（移植的 Python 测试，加上假的 Google 回复）
- **真实 Google API**：从哥伦比亚大学附近说 "Take me to the Butler Library"，0.53 秒拿到结果
  - 找到 Butler Library，路线全程 235 米
  - 第一句播报：「已找到Butler Library，全程约235米，步行约3分钟」
  - 原地再报一次 GPS：只更新进度，不再请求 Google，也不重复播报
- App 编译没有警告；真 iPhone 16 Pro 上视频和 YOLO 正常
- 清理以后重新编译通过，本机导航 37/37 仍然通过

## 待办（按顺序）

1. **限制 Google 密钥**（你自己在 Google Cloud Console 里做）：
   - 测试时用错误的 bundle ID 也能返回 200，说明现在谁拿到密钥都能用
   - 要做的设置：
     1. Application restrictions → iOS apps → `com.hongyihao.navaid`
     2. API restrictions → 只勾 Places API (New) 和 Routes API
     3. 设每日配额
   - 设好后再测一次，应该返回 403
   - 注意：设好以后，Python 服务器用不了这把密钥
2. **模块 2：iPhone 本机识别 ESP32 的录音**（还没开始）
   - 用 Apple Speech 识别 16 kHz 录音（en-US），结果交给 `LocalNavigator.setDestination(heard:)`
   - 入口在 `Bridge.finishAudio()`，现在本机模式只记一条日志
3. 超声波：App 里显示 `{"t":"ultrasonic"}`，本机模式现在直接忽略
4. 模块 2 确认能用以后，经你同意，把云端相关的东西移到 `legacy/`：
   - `server/`、`voice_recognized/`、`Dockerfile`、`.gcloudignore`、`deploy/`
   - App 里的 `CloudClient.swift` 和云端模式
5. 下面「代码检查」里列的清理
6. 告诉队友：
   - `esp32_file/main.py` 被改名成 `nav_main.py`，开机不会自动运行
   - ESP32 端扬声器接收和播放还没做
7. 语音延迟：一句话要等差不多和它一样长的时间才传完（约 96 KB / 6 秒）
   - 可以缩短句子、用 μ-law 压缩，或者边收边播

## 已清理（2026-12-04）

- 删除：
  - `app/app.xcodeproj`（空项目）
  - `app/legacy/JPEGImage.swift`
  - 设置页里重复的「状态」行
  - 用不到的 `Place.address`、`Place.placeID`、`WalkRoute.duration`（Google 请求也不再要这些字段）
- 改正：`Bridge.sendObstaclesToDevice` 上面放错的注释
- 模拟 ESP32 移到 `app/legacy/simulation/`，不再编译进 App：
  - `FakeDevice.swift`
  - `test_image.jpg`、`test_audio.wav`
  - `simulate_walk.sh`
  - `SimulationHelpers.swift`（从 BLEProtocol.swift 移出的 `RGB565.encode`、`RGB565.packets`、`SpeakerAssembler`）
- Bridge 里的模拟开关和相关代码都删了
  - 测试模式里没有「模拟 ESP32」分区了
  - 启动参数 `-simulateDevice` 也没有了
- 保留的：
  - 测试模式仍然接受 Xcode 底部定位按钮模拟的位置，真实模式不接受
  - 启动参数 `-startMode`、`-openPhoneCamera` 还在

## 代码检查（2026-12-04，还没改）

### 重复或冲突的界面
- `TestModeView.swift`：有两个都叫「导航」的分区（`NavigationInfoSection` 和第 71–78 行的状态区）
- `RealModeView.swift` 第 26–30 行的「导航」分区和 `NavigationInfoSection` 几乎一样
- `RealModeView.DeviceStatusRow` 和 `SharedViews.DeviceSection` 做的事一样（状态 + 断开按钮 + 选设备）
- 障碍物列表写了两遍：`CameraSection` 和 `PhoneCameraView`

### 重复的代码
- `MapsError`（GoogleMaps.swift）和 `CloudError`（CloudClient.swift）完全一样
- `Bridge.handleGPS` 把 lat/lng 解析了两遍（第 213 和 220 行）
- 有两个 `ObstacleDetector`（Bridge 一个，PhoneCamera 一个）：两边都用时，YOLO 模型会在内存里加载两份
- `LocationProvider`：同样的状态文字写了两遍（没有定位权限、模拟器提示）
- `"zh-CN"` 写在两个地方：`SpeechEngine.language`、`GoogleMapsClient.language`
- 导航逻辑 Python 和 Swift 各有一份：
  - `route_progress.py` ↔ NavigationCore.swift
  - `nav_server.py` ↔ GoogleMaps.swift
  - `device.py` ↔ LocalNavigator.swift
  - 改一边要记得改另一边，直到云端移进 legacy

### 过时的注释和名字（换成本机导航以后）
- 下面这些注释还在说「云端」：
  - Bridge 类注释「中转站…→ 云端」
  - `receivePhoneLocation`「发给云端」
  - `show`「显示云端回复」
  - RouteAnnouncer「云端每 2 秒」
- 名字还叫 cloud：
  - `cloudStatus` 和 `checkCloud()` 现在也显示 Google 的状态
  - 出错时发给 ESP32 的永远是 `{"t":"error","msg":"cloud"}`
- `README.md`、`README_CN.md`、`docs/ble_protocol.md` 的架构图还是「iPhone → 云端」，也还写着「照片」

### 固件（队友负责，只记录）
- `demo.py` 导入 `risk_model`，但这个文件不存在，一运行就出错
- `physics_features.py`、`model_weights.bin` 没有任何文件用到，看起来是缺的 risk_model 的一部分
- `hid_service.py`（1014 行）、`hid_keystore.py`、`ble_advertising.py` 没有任何文件导入
- `esp32_record_upload.py` 和 `board_network.py`：旧的 Wi-Fi 上传到云端的方式，不要云端以后用不到
- `esp32_file/README.md` 写的是 `main.py`，实际文件叫 `nav_main.py`
- `demos/` 不是重复：它们是调用主模块的小测试

## 下次怎么接着做

- 编译 App：用 Xcode 打开 `app/NavAid.xcodeproj`，选 iPhone，按 ⌘R
  - 需要真的 ESP32 和真的 iPhone（模拟 ESP32 已经移到 `app/legacy/simulation/`）
- 本机导航要先在 App 设置里选「iPhone + Google」，并填 Google 密钥
- 密钥的本地副本在 `voice_recognized/api.txt`（已经在 .gitignore 里）。不要提交，也不要贴到聊天或日志里
- 规矩：
  - 一次只做一个模块，做完停下来确认
  - 不删除文件，移到 legacy/
  - git 由你自己操作
  - 固件是队友负责

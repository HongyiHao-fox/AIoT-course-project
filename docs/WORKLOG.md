# 工作记录（下次从这里接着做）

最后更新：2026-12-06

## 现在的系统

```
ESP32-S3（队友的固件 esp32_file/）
  │ 蓝牙 LE（docs/ble_protocol.md）
  ▼
iPhone App（app/NavAid）
  ├─ 视频：160×120 RGB565 → YOLO26s（手机上）→ obstacles 发回 ESP32
  ├─ 导航：iPhone 直接调用 Google Places + Routes（默认，"本机模式"）
  │        或者转发给云端 server/app.py（设置里切换，"云端模式"，备用）
  ├─ 路线语音：iOS 合成英文语音（en-US）→ 8 kHz PCM → SPEAKER 特征发给 ESP32，也可以在 iPhone 上播放
  └─ 视觉提醒：导航中 YOLO 多帧确认 → "Pedestrian / Bicycle / Car ahead."，优先级低于路线语音
```

决定（2026-12-04）：不要云端服务器，iPhone 直接调用 Google（方案 B）。密钥填在 App 的设置里，只存在手机上。

决定（2026-12-06，取代 12-04 的 zh-CN）：用户听到的播报全部用英文（en-US）：Google 指令、概况、转弯、到达、出错提示、视觉提醒、板端紧急提示音。界面、串口日志和说明可以用中文。街道和目的地保留正式名称。

## 已完成

| 日期 | 内容 | 主要文件 |
|---|---|---|
| 12-03 | 接收队友的新视频（VIDEO 特征，RGB565），旧的 JPEG 代码移到 `app/legacy/` | BLEProtocol.swift（VideoFramer、RGB565）、Bridge.swift |
| 12-04 | 路线语音：概况、每一步、转弯前 20 米提醒、到达；发给 ESP32 扬声器，也可以在 iPhone 上播放 | RouteAnnouncer.swift、SpeechEngine.swift、BLEManager.swift（sendSpeaker）、BLEProtocol.swift（SpeakerStream） |
| 12-04 | 模块 1：iPhone 本机导航（移植自 route_progress.py、nav_server.py、device.py） | NavigationCore.swift、GoogleMaps.swift、LocalNavigator.swift |
| 12-04 | 清理（A 组）+ 模拟 ESP32 移到 `app/legacy/simulation/`：只在真 ESP32 + 真 iPhone 上运行 | 见下面「已清理」 |
| 12-06 | 英文逐步播报：en-US 声音和 Google 指令；按 行程 / 路线 / 步骤 去重（`trip`、`route`、`step`）；过滤无效、过旧（>10 秒）、精度差（>65 米）的定位；到达后结束行程；「结束导航」按钮 | RouteAnnouncer.swift、LocalNavigator.swift、NavigationCore.swift（FixFilter）、server/app.py、server/device.py、nav_server.py |
| 12-06 | YOLO 主动提醒（行人、自行车、汽车）：跨帧匹配、最近 3 帧 2 次在中间、离场 / 冷却 / 断帧处理 | ObstacleAlerter.swift、Bridge.handleFrame |
| 12-06 | 语音优先级：紧急告警 > 路线 > 视觉；过期的不说；中途停发（协议 v2：hello、speech_cancel、speech、emergency） | SpeechQueue.swift、BLEManager.swift、固件 speaker_stream.py、speaker.py、ble.py、nav_main.py |
| 12-06 | 测试：`app/Tests/`（Swift，GPS 轨迹、检测框、模拟 BLE）+ `esp32_file/tests/`（固件回放） | `app/Tests/run_tests.sh` |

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

## 测试结果（2026-12-06）

- `app/Tests/run_tests.sh`：Swift 134 项全部通过，固件回放 28 项全部通过；`pytest server voice_recognized` 26 项通过
- iOS 模拟器编译通过，没有警告
- 真实 Whisper 识别 `app/legacy/simulation/test_audio.wav`："Take me to the Butler Library" → 云端（假的 Google）回 dest ok + nav ok，Google 请求都是 en-US
- 还没在真机上验证：真实 GPS 步行、紧急提示音（文件要自己生成，见 `esp32_file/README.md`）

### 真机测试（2026-12-06，测试模式，输入目的地）

- 正常：ESP32 固件协议 v2；英文语音从 ESP32 喇叭播出；紧急告警打断路线语音，解除后从句首重播；换目的地时，iPhone 和 ESP32 上的旧语音都被停掉、取消，然后播新路线
- 问题：两次「ESP32 已断开」，都在 ESP32 刚开始播一句较长的路线语音时。App 只有点按钮才会断开，所以问题在板子那边，原因还不知道
- 已改：
  - 超过一小时的路程说 "about 2 hours 10 minutes"，不再说 "about 130 minutes"
  - 固件 `_print_received`：App 发的 nav 消息不再被当成旧云端结果打印（以前串口会打出「字段无效」）
  - App 日志在「ESP32 已断开」后面加一行「ESP32 断开原因：…」：「突然没信号」是板子重启、掉电或卡住；「主动断开」是固件 `main()` 出错退出
- 下一步：板子接电脑，用 Thonny 看断开那一刻的串口输出；记下板子断开后会不会自己连回来、用什么供电

### App 里的「说目的地」按钮（2026-12-07）

- 真实模式和测试模式都有。按下后 App 在 RX 发 `{"t":"record"}`，板子像按了一次录音键一样录 5 秒，然后照常发 `audio_start` / PCM / `audio_end`
- 板子先回复：`{"t":"record","state":"start","seconds":5}`，紧急告警时回 `busy`；正在录音时不回复。App 3 秒等不到回复就恢复按钮，并写日志
- 改了：`navaid/ble.py`（`record_pending`）、`nav_main.py`（`_want_recording`，实体按键也走这里）、`Bridge.swift`、`SharedViews.swift`（`RecordButton`）、两个模式页面、`docs/ble_protocol.md`
- 板子要重新上传 `navaid/ble.py` 和 `nav_main.py`
- 真机试过：按钮发出请求，板子回复开始录音，App 收到 5.0 秒录音
- 测试：Swift 134 项、固件 35 项全部通过，模拟器编译通过
- 断开原因日志改成只在 iOS 报错时记：App 连不上时每隔几秒会重试，取消上一次连接不算断开

### 模块 2：iPhone 本机识别 ESP32 的录音（2026-12-07）

- `AudioRecognizer.swift`：`Transcriber` 协议和 `AppleTranscriber`（Apple Speech，en-US）。手机支持就离线识别，不支持时用 Apple 的服务器；30 秒超时；录音里没人说话当成没听清
- `LocalNavigator.setDestination(recording:transcriber:failed:)`：识别成文字后交给 `setDestination(heard:)`。识别出错也当成没听清（ESP32 会说请再说一次），原因写进日志「识别失败：…」
- `Bridge.finishAudio()`：本机模式日志「录音 5.0 秒，正在 iPhone 上识别…」→「听到：…」→ 目的地、路线
- `Info.plist` 加了 `NSSpeechRecognitionUsageDescription`。第一次识别时 iPhone 会问要不要允许语音识别
- 测试：Mac 上用假的识别器测了识别成功、没人说话、出错三种情况。Swift 144 项、固件 35 项全部通过，模拟器编译没有警告
- 还没在真机上试真正的识别

## 待办（按顺序）

1. **限制 Google 密钥**（你自己在 Google Cloud Console 里做）：
   - 测试时用错误的 bundle ID 也能返回 200，说明现在谁拿到密钥都能用
   - 要做的设置：
     1. Application restrictions → iOS apps → `com.hongyihao.navaid`
     2. API restrictions → 只勾 Places API (New) 和 Routes API
     3. 设每日配额
   - 设好后再测一次，应该返回 403
   - 注意：设好以后，Python 服务器用不了这把密钥
2. **真机试模块 2**：本机模式按「说目的地」，说 "Take me to the Butler Library"
3. 超声波：App 里显示 `{"t":"ultrasonic"}`，本机模式现在直接忽略
4. 模块 2 确认能用以后，经你同意，把云端相关的东西移到 `legacy/`：
   - `server/`、`voice_recognized/`、`Dockerfile`、`.gcloudignore`、`deploy/`
   - App 里的 `CloudClient.swift` 和云端模式
5. 下面「代码检查」里列的清理
6. 告诉队友（固件这次按需求改了）：
   - `navaid/speaker_stream.py`：`cut`、`cancel`、`version`；`navaid/ble.py`：`_dispatch`（hello、speech_cancel）
   - `drivers/speaker.py`：路线 / 视觉两类片段、`interrupt()`、视觉片段最多等 2.5 秒、播放事件
   - `nav_main.py`：紧急告警和按键改用 `speaker.interrupt()`；`_report_to_phone` 回 hello、报告 speech / emergency
   - 板端要上传 `/emergency_warning.wav`（英文，做法见 `esp32_file/README.md`）
   - 电脑测试：`python -m pytest -q esp32_file/tests`
8. 真机验证（见下面「真机最短验证步骤」）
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
- ~~`Bridge.handleGPS` 把 lat/lng 解析了两遍~~（12-06 已改，同时加了 FixFilter）
- 有两个 `ObstacleDetector`（Bridge 一个，PhoneCamera 一个）：两边都用时，YOLO 模型会在内存里加载两份
- `LocationProvider`：同样的状态文字写了两遍（没有定位权限、模拟器提示）
- ~~`"zh-CN"` 写在两个地方~~（12-06 已改：`GoogleMapsClient.language` 用 `SpeechEngine.language` = en-US）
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

## 真机最短验证步骤

1. ESP32：上传 `firmware/` 和 `/emergency_warning.wav`，Ctrl+D 重启
2. iPhone：Xcode 装 App，测试模式 →「路线语音」点「朗读」：ESP32 喇叭说 "In 20 meters, turn left."
3. 本机导航：设置选「iPhone + Google」，测试模式「位置来源」选 iPhone GPS，输入 "Butler Library" 发送，边走边听：概况、当前指令、转弯前 "In 20 meters, …"、转弯后新指令、"You’ve arrived at …"
4. 本机语音：设置选「iPhone + Google」，按 App 的「说目的地」或 ESP32 录音键，说 "Take me to the Butler Library"，日志「听到：…」，喇叭播英文概况
5. 云端导航：电脑运行 `python server/app.py`，App 设置里导航方式选「云端服务器」并填地址；真实模式按 ESP32 录音键说 "Take me to the Butler Library"，日志「听到：…」，喇叭播英文概况
6. YOLO：导航中让自行车从右边进入画面中间，只听到一次 "Bicycle ahead."
7. 紧急：导航中用手挡住超声波（30 cm 以内），喇叭停下路线语音、播提示音；移开后路线语音从句首重播，不补视觉提醒

## 下次怎么接着做

- 编译 App：用 Xcode 打开 `app/NavAid.xcodeproj`，选 iPhone，按 ⌘R
  - 需要真的 ESP32 和真的 iPhone（模拟 ESP32 已经移到 `app/legacy/simulation/`）
- 本机导航要先在 App 设置里选「iPhone + Google」，并填 Google 密钥
- 不用真机的测试：`PYTHON=~/miniconda3/envs/AIoT/bin/python app/Tests/run_tests.sh`
- 密钥的本地副本在 `voice_recognized/api.txt`（已经在 .gitignore 里）。不要提交，也不要贴到聊天或日志里
- 规矩：
  - 一次只做一个模块，做完停下来确认
  - 不删除文件，移到 legacy/
  - git 由你自己操作
  - 固件是队友负责

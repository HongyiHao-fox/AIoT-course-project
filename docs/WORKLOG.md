# 工作记录

最后更新：2026-12-07

## 现在的系统

```
ESP32-S3（队友的固件 esp32_file/）
  │ 蓝牙 LE（docs/ble_protocol.md）
  ▼
iPhone App（app/NavAid）
  ├─ 视频：160×120 RGB565 → YOLO26s（手机上）→ obstacles 发回 ESP32
  ├─ 目的地：ESP32 录音 → iPhone 上识别（Apple Speech，en-US）
  ├─ 导航：iPhone 直接调用 Google Places + Routes，iPhone GPS 跟踪进度
  ├─ 路线语音：iOS 合成英文语音（en-US）→ 8 kHz PCM → SPEAKER 特征发给 ESP32，也可以在 iPhone 上播放
  └─ 视觉提醒：导航中 YOLO 多帧确认 → "Pedestrian / Bicycle / Car ahead."，优先级低于路线语音
```

决定（2026-12-04）：不要云端服务器，iPhone 直接调用 Google（方案 B）。密钥填在 App 的设置里，只存在手机上。12-07 云端已经整个移到 `legacy/cloud/`，App 里不再有云端模式。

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

### 代码检查第 2 步：停掉没用的蓝牙消息（2026-12-07）

- App 不再发 `obstacles`（以前每识别一帧发一次，板子只打印）。PhoneCamera 每秒发一次的也去掉了
- 固件不再发 `ultrasonic`（以前每 500 ms 一次，App 丢掉），也不再为它暂停视频（`DISTANCE_TX_GUARD_MS`）。超声波照常参与紧急判定 **（12-08 撤回：固件回到 d24f034，见下面「12-08」）**
- 去掉「ESP32 GPS」：测试模式的位置来源选项、`setLocationSource`、`handleGPS`、`LocationProvider.stop()`。现在只用 iPhone GPS（`LocationProvider` 已经用 FixFilter 过滤）
- 固件 `navaid/navigation.py` 移到 `esp32_file/archive/navaid/`；`_print_received` 只打印；`NavAidBLE(on_navigation=)` 参数去掉 **（12-08 撤回）**
- `RouteAnnouncer` 去掉旧云端消息的兼容：没有 `trip` 的 `dest` / `nav`、没有 `step` 的 `nav` 不播（`not_understood`、`no_destination` 照旧）
- 保留：`heard` / `dest` / `nav` 照样发给板子（串口里看导航进度）
- 测试：Swift 237 项、固件 35 项全部通过，模拟器编译没有警告；`docs/ble_protocol.md`、`esp32_file/README.md` 已更新

### YOLO 左右方向建议（2026-12-08）

- `ObstacleAlerter`：导航中，很近的行人、自行车、汽车（框 ≥ 画面 5%，最近 3 帧有 2 帧在同一边）在左边 → "Go right."，在右边 → "Go left."
- 同一个目标离开那一边之前只说一次（冷却 10 秒），同一方向两次至少隔 5 秒；两边都有近的目标时不说；前方提醒（"Bicycle ahead."）优先，一帧最多一句
- 走现有的视觉提醒通道（优先级低于路线语音和紧急告警，过期不播）；固件不用改
- 测试：场景 2b 8 种情况；Swift 247 项、固件 36 项全部通过，模拟器编译通过
- 还没在真机上试；左右按 ESP32 画面判断，假设摄像头朝前、画面没有镜像

### 固件回到 d24f034，App 重新清理云端（2026-12-08）

- 12-07 的提交 `2bf9a15` 被 `git reset --hard` 丢掉了。固件保持队友的 `d24f034`（fix inmp441），板子不用重新上传
- 只把 `2bf9a15` 里 App、测试、README、requirements、.gitignore 的部分重新应用；固件和 `esp32_file/` 的改动不要
- 固件照旧每 500 ms 发一次 `ultrasonic`，App 丢掉；App 不再发 `obstacles`，板子不受影响
- `d6b00ec` 删掉的 `server/` 从历史里找回，放到 `legacy/cloud/server/`；`voice_recognized/`、`.gcloudignore` 也移到 `legacy/cloud/`
- `docs/` 用清理后的版本，`legacy/docs/` 是清理前的旧版

### 清理云端（2026-12-07）

- 移到 `legacy/cloud/`：`server/`、`deploy/`、`voice_recognized/`（密钥文件也在里面，仍被 git 忽略）、`Dockerfile`、`.gcloudignore`；`CloudClient.swift` 移到 `app/legacy/`
- App：去掉云端模式和设置里的服务器地址、设备密码；`cloudStatus` / `checkCloud()` 改名为 `navStatus` / `checkNavigation()`；不再给 ESP32 发 `{"t":"error","msg":"cloud"}`；Info.plist 去掉局域网权限和允许 http
- 测试：`walk_fixture.py` 不再需要服务器（生成的轨迹和路线跟以前完全一样），去掉了「云端导航」那一段；每个 GPS 都和 Python 的判断对照，所以项数变多。Swift 236 项、固件 36 项全部通过，模拟器编译没有警告
- `requirements.txt` 只剩 pytest 和导出 YOLO 用的包；README、README_CN、`docs/ble_protocol.md` 按现在的架构重写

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
2. **真机试模块 2**：按「说目的地」，说 "Take me to the Butler Library"（麦克风现在是 INMP441 左声道）
3. ~~告诉队友固件这次改了~~（12-08：固件回到 d24f034，这一条不做了；板上的 `navaid/navigation.py` 不要删）
   - 还没决定：v1 兼容代码（App 兼容旧固件、固件兼容旧 App）。所有板子都刷新固件以后可以删
4. ~~**代码检查（12-07）第 3 步：合并重复**~~（12-08 已清理）：
   - 删除 `rader_data/`（和 `esp32_file/host/dual_radar.py`、`firmware/risk/` 重复）；模型文件 `model.pth` 移到 `esp32_file/host/`，现在 `host/dual_radar.py` 能找到它
   - 删除 `demos/record_left.py`（复制了 `drivers/microphone.record_wav`）和 `archive/risk_prototype/physics_features.py`
   - 障碍物列表合并成 `ObstacleRows`；两处共用 `ObstacleDetector.shared`，YOLO 模型只加载一份
   - `esp32_file/README.md` 里和 `docs/ble_protocol.md` 重复的 UUID 表、VIDEO 组帧、语音优先级改成链接
   - 还剩：`TestModeView` 里有两个都叫「Navigation」的分区（`NavigationInfoSection` 和状态区）。`DeviceStatusRow` 已不存在，`MapsError` 现在没有重复了（`CloudError` 只在 `legacy/` 里）
5. ~~**代码检查（12-07）第 4 步：小清理**~~（12-08 已清理）：删除 `SpeechQueue.isIdle`、`NavAidBLE(on_navigation=)` 参数、`_send_record_state` 的 `**fields`、过时的 `FEATURE_NAMES`；`ObstacleAlerter.trackCount` 保留（它是测试「到达时清空跟踪」的唯一办法）；`esp32_file/README.md` 的「默认右声道」指的是 `demos/microphone.py`，是对的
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
  - 启动参数 `-startMode settings`（打开 Settings）、`-startMode test`（再进 Test Mode）、`-openPhoneCamera YES`（Test Mode 里直接打开 iPhone 摄像头）还在，模拟器测试用

## 重做主界面（2026-12-08）

- App 只有一个主界面（原来的 Real Mode：「Reconnect」「Say Destination」两个大按钮），启动后直接进入，不再有选模式的首页（`HomeView`、`ModeCard` 已删）
- Test Mode 藏在 Settings（右上角齿轮）最下面的「Test Mode」，在 Settings 的导航栈里打开；里面不再有自己的齿轮按钮
- `Bridge.mode` 从启动起就是 `.real`（不用等界面出现）；`enter(.test)` / `enter(.real)` 重复调用没有副作用。打开 Test Mode 进入测试模式，离开 Test Mode 或关掉 Settings 就回到 Real Mode（模拟位置立刻不再接受）
- 删除 `leaveMode()`；`-startMode real` 不再需要
- 在模拟器上用 `xcodebuild` 编译、启动并截图确认：启动是主界面，Settings 里有 Test Mode，`-startMode test` 能进 Test Mode，日志依次是 Real Mode → Entered Test Mode
- 换人用 ESP32（Disconnect）和选设备（Choose Device）现在要进 Settings → Test Mode，主界面没有这两个入口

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
  - ~~改一边要记得改另一边，直到云端移进 legacy~~（12-07 已移到 `legacy/cloud/`，只维护 Swift）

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
3. 本机导航：设置里填 Google 密钥，测试模式「位置来源」选 iPhone GPS，输入 "Butler Library" 发送，边走边听：概况、当前指令、转弯前 "In 20 meters, …"、转弯后新指令、"You’ve arrived at …"
4. 语音设目的地：按 App 的「说目的地」或 ESP32 录音键，说 "Take me to the Butler Library"，日志「听到：…」，喇叭播英文概况
5. YOLO：导航中让自行车从右边进入画面中间，只听到一次 "Bicycle ahead."
6. 紧急：导航中用手挡住超声波（30 cm 以内），喇叭停下路线语音、播提示音；移开后路线语音从句首重播，不补视觉提醒

## 下次怎么接着做

- 编译 App：用 Xcode 打开 `app/NavAid.xcodeproj`，选 iPhone，按 ⌘R
  - 需要真的 ESP32 和真的 iPhone（模拟 ESP32 已经移到 `app/legacy/simulation/`）
- 导航要先在 App 设置里填 Google 密钥
- 不用真机的测试：`PYTHON=~/miniconda3/envs/AIoT/bin/python app/Tests/run_tests.sh`
- 密钥的本地副本在 `legacy/cloud/voice_recognized/api.txt`（已经在 .gitignore 里）。不要提交，也不要贴到聊天或日志里
- 规矩：
  - 一次只做一个模块，做完停下来确认
  - 不删除文件，移到 legacy/
  - git 由你自己操作
  - 固件是队友负责

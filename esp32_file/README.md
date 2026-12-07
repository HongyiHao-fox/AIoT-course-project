# ESP32-S3 导航固件

| 目录 | 用途 |
| --- | --- |
| [firmware/](firmware/) | 板端文件系统。开机入口为 `main.py`，导航与紧急播报的主循环在 [nav_main.py](firmware/nav_main.py)。 |
| [firmware/drivers/](firmware/drivers/) | 雷达、超声波、摄像头、麦克风和扬声器驱动。 |
| [firmware/navaid/](firmware/navaid/) | NavAid BLE 服务、路线数据和语音分包解析。 |
| [firmware/risk/](firmware/risk/) | 特征计算、风险规则、板端推理和 float32 权重。 |
| [demos/](demos/) | 单个外设和风险融合的板端联调入口。 |
| [host/](host/) | 电脑上的 PyTorch 参考模型和本地训练权重。在 `esp32_file/` 中运行 `python host/dual_radar.py`，每行输入一帧 JSON。 |
| [archive/](archive/) | 现行导航未调用的 Wi-Fi 上传、BLE HID、PyCameraESP 服务及资源、早期风险原型与旧字节码。 |

## 部署到 ESP32-S3

1. 在 Thonny 中选择 MicroPython (ESP32) 和 COM3，按 Ctrl+C 停止当前程序。
2. 打开本地 `firmware/`，把**里面的文件和目录**上传到板端根目录。保持 `drivers/`、`navaid/` 和 `risk/` 的结构。板端应能看到 `/main.py`、`/nav_main.py` 和 `/risk/dual_radar_f32.bin`。
3. 将危险提示音放在板端 `/emergency_warning.wav`，格式为 16 位 PCM WAV。按 Ctrl+D 软重启，串口会显示模型加载状态。
4. 需要单独联调时，把电脑上的 `demos/` 整个上传到板端 `/demos/`，停止导航后在 REPL 调用对应示例。


## GPIO 与元器件接线表

适用于本项目的 Freenove ESP32-S3 WROOM 摄像头板。按板上引出的 GPIO 编号查找，输入、输出均以 ESP32 为参照。新增或移动器件时，同步更新表中的 GPIO、器件信号名及相应模块的引脚配置。

**GPIO40 已有冲突。** 录音按键按下时会把板载 SD 卡的 DAT0 拉到地。项目需要保留 SD 卡，启用卡槽前需迁移按键接线并同步修改 `nav_main.py` 的 `BUTTON_PIN`。当前开机程序尚未挂载 SD 卡。[开机配置](firmware/nav_main.py) · [SD 卡槽配置](archive/pycameresp/pycameresp.py)

| GPIO | 元器件及接口 | 用途与板载复用 |
| --- | --- | --- |
| GPIO0 | 板载 BOOT 按键 | 下载模式选择，保留给启动和烧录 |
| GPIO1 | I2S 麦克风 SD / DOUT | I2S0 音频数据输入 |
| GPIO2 | LD2451 RX | ESP32 UART1 TX 输出，板图同时标有 IO2 指示灯 |
| GPIO3 | 1 号 HC-SR04 TRIG | 触发输出，复位时也是 JTAG 配置脚 |
| GPIO4 | GC0308 SIOD | SCCB 配置数据 |
| GPIO5 | GC0308 SIOC | SCCB 配置时钟 |
| GPIO6 | GC0308 VSYNC | 帧同步输入 |
| GPIO7 | GC0308 HREF | 行有效输入 |
| GPIO8 | GC0308 D2（板图 Y4） | 像素数据输入 |
| GPIO9 | GC0308 D1（板图 Y3） | 像素数据输入 |
| GPIO10 | GC0308 D3（板图 Y5） | 像素数据输入 |
| GPIO11 | GC0308 D0（板图 Y2） | 像素数据输入 |
| GPIO12 | GC0308 D4（板图 Y6） | 像素数据输入 |
| GPIO13 | GC0308 PCLK | 像素时钟输入 |
| GPIO14 | I2S 麦克风 SCK / BCLK | I2S0 位时钟输出 |
| GPIO15 | GC0308 XCLK | 摄像头主时钟输出 |
| GPIO16 | GC0308 D7（板图 Y9） | 像素数据输入 |
| GPIO17 | GC0308 D6（板图 Y8） | 像素数据输入，雷达独立示例默认也用作 UART1 TX |
| GPIO18 | GC0308 D5（板图 Y7） | 像素数据输入，雷达独立示例默认也用作 UART1 RX |
| GPIO19 | 1 号 HC-SR04 ECHO | 经分压输入，同时连接 USB-OTG D−。测距时使用 USB-UART 口调试 |
| GPIO20 | 板载 USB-OTG D+ | 本板实测空脚配置下拉后仍读高，保留给 USB |
| GPIO21 | I2S 麦克风 WS / LRCLK | I2S0 声道选择时钟输出 |
| GPIO35、36、37 | 模组内置 PSRAM | 为板载内存保留 |
| GPIO38 | 板载 SD 卡 CMD | SDMMC 命令线 |
| GPIO39 | 板载 SD 卡 CLK | SDMMC 时钟，同时为外部 JTAG 的 MTCK |
| **GPIO40** | **板载 SD 卡 DAT0、录音按键** | **共用同一信号线**，当前按键配置为上拉输入、低电平按下。同时为外部 JTAG 的 MTDO |
| GPIO41 | 喇叭功放 WS / LRCLK | I2S1 声道选择时钟输出，板图复用信号为 JTAG MTDI |
| GPIO42 | 喇叭功放 BCLK / SCK | I2S1 位时钟输出，板图复用信号为 JTAG MTMS |
| GPIO43 | 板载 USB-UART 桥 RX | ESP32 UART0 TX，串口日志及 Thonny 调试 |
| GPIO44 | 板载 USB-UART 桥 TX | ESP32 UART0 RX，下载及 Thonny 输入 |
| GPIO45 | 2 号 HC-SR04 TRIG | 触发输出，复位配置脚；接线方案使用 10 kΩ 下拉 |
| GPIO46 | 2 号 HC-SR04 ECHO | 经分压输入，进入下载模式时需保持低电平 |
| GPIO47 | 喇叭功放 DIN | ESP32 的 I2S1 DOUT，输出语音采样 |
| GPIO48 | LD2451 TX | ESP32 UART1 RX 输入，同时连接板载 WS2812 数据端 |

两只标准 HC-SR04 共用 5V 和 GND。每只 ECHO 各经一组分压接 GPIO：ECHO 经 2.2 kΩ 接分压中点，中点再经 3.3 kΩ 接 GND。NavAid BLE 使用片内无线电，无需分配排针。固件接线见[摄像头](firmware/drivers/camera_stream.py)、[麦克风](firmware/drivers/microphone.py)和[超声波](firmware/drivers/ultrasonic.py)。板载复用可核对 [Freenove 板图](https://docs.freenove.com/projects/fnk0085/en/latest/fnk0085/codes/C/Preface.html)和[双 USB 接口说明](https://docs.freenove.com/projects/fnk0085/en/latest/fnk0085/codes/C/35_USB.html)。

## 板端示例

雷达、超声波、BLE、麦克风和摄像头的示例都从 `demos` 包导入。要同时验证两个传感器的危险等级，在 REPL 执行以下命令。按 Ctrl+C 结束。

```python
from demos import sensor_risk_test
sensor_risk_test.run()
```

## 开机通过蓝牙发送画面

入口沿用 LD2451 的 RX GPIO48、TX GPIO2 和录音按键 GPIO40。视频传输只需 BLE 连接。

板端将雷达风险与两路超声波距离合并。等级达到紧急时，暂停导航语音，优先播放本地 `/emergency_warning.wav`（16 位 PCM WAV）。同一次持续危险播报一次，危险解除且提示播完后，从被打断的句首恢复。提示文件缺失时串口会打印文件名和错误，仍可测试中断与恢复。

串口会在第一帧及之后每十帧打印已提交给 BLE 的完整帧数。按下录音键后暂停视频，录音发送结束后从新帧恢复。断线时丢弃未完成帧，重连后重新采集。

## App 对接用 BLE 接口表

ESP32 广播名为 `NavAid`。手机按服务 UUID `ECA0D6CE-14EC-4EE6-8A95-332AFF8B42D4` 扫描并连接。该服务包含以下五个 GATT 特征。

| 特征 | UUID | 方向和操作 | 数据格式 |
| --- | --- | --- | --- |
| `VIDEO` | `67B1D4F3-E28C-48B6-9C13-4D96B137F470` | ESP32 → App，Notify | 每次通知是一段 RGB565 图像，开头有 6 字节包头。ESP32 在连接后自动发送。 |
| `TX` | `81E9E9B4-88EE-46F0-BB3F-BB276BBB7939` | ESP32 → App，Notify | UTF-8 JSON，每条以 LF（`0A`）结束。先跨通知拼出完整一行再解析。 |
| `AUDIO` | `72AF6DDF-3A78-489A-8D63-D5432587E214` | ESP32 → App，Notify | 原始 PCM，16 kHz、16 位小端、有符号、单声道。按通知顺序拼接。 |
| `RX` | `B1563454-43C7-4E07-AC64-5E5B8706901C` | App → ESP32，Write 或 Write Without Response | 导航结果等单行 UTF-8 JSON，末尾追加 LF。可分包写入，默认每条最多 32 KiB。 |
| `SPEAKER` | `1314016D-65DB-4D72-929F-119DEE8B1BEA` | App → ESP32，Write 或 Write Without Response | 每句话以 `NVSP`、UInt16 编号、UInt16 采样率、UInt32 PCM 字节数开头，再接有符号 16 位单声道 PCM。整数和采样均为小端。 |

### 路线语音播放与延迟测试

在 NavAid 测试模式的「路线语音」输入一句话并点「朗读」。板端从收到片头起暂停视频，收齐整句后依次播放。串口依次显示「收到语音 #编号」「开始播放 #编号」「播放完成 #编号」。最后一段播放完后恢复视频。播放中按录音键会先停止输出，等录音及上传结束后从句首重播。断线时清除旧连接的语音。

测约 6 秒的一句话时，从点「朗读」计时到实际听到第一个字，记录秒数。8000 Hz 单声道 16 位的 6 秒语音包含 96,000 字节。若 App 提示固件没有扬声器特征，可以关闭再打开 iPhone 蓝牙并重连。解析器的电脑测试可在 `esp32_file/firmware/` 中运行 `python -c "from navaid import speaker_stream; speaker_stream.verify_parser()"`。

录音由板上按键触发。以第 1 次录音为例，`TX` 先发送 `{"t":"audio_start","id":1,"rate":16000,"bits":16,"ch":1,"bytes":160000}`，随后 `AUDIO` 发送 5 秒 PCM，最后 `TX` 发送 `{"t":"audio_end","id":1}`。LD2451 目标报告目前输出到板端串口。

### TX 超声波距离

手机连接后订阅 `TX`。板端交替触发两只 HC-SR04，两次触发至少相隔 65 ms。每约 500 ms 向手机轮流上报一只探头的读数，每只探头约每秒上报一次。录音和音频发送期间暂停 BLE 测距上报，本地危险判定继续运行。按 LF 拼出完整 JSON 后，读取 `t` 为 `ultrasonic` 的消息：

```json
{"t":"ultrasonic","id":1,"cm":23.5}
{"t":"ultrasonic","id":2,"cm":null}
```

`id` 对应探头编号，1 号用 TRIG GPIO3、ECHO GPIO19，2 号用 TRIG GPIO45、ECHO GPIO46。`cm` 是以厘米为单位、保留一位小数的距离。超时、ECHO 初始为高或超出 2–400 cm 范围时发送 `null`，表示这次没有有效距离。

### VIDEO 通知格式与组帧

| 字节位置（从 0 开始） | 字段 | 含义 |
| --- | --- | --- |
| 0–1 | `frame_id` | 小端 UInt16 帧号，65535 之后回到 0。 |
| 2–3 | `offset` | 小端 UInt16，本段图像数据在帧内的字节偏移。首包为 0。 |
| 4–5 | `total` | 小端 UInt16，整帧长度，当前固定为 38400（160 × 120 × 2）。 |
| 6 至末尾 | `payload` | 摄像头输出的原始 RGB565 字节。像素的两个字节沿用摄像头驱动的顺序。 |

整条通知最多 `min(MTU - 3, 180)` 字节。以 180 字节的通知为例，首包包头 `01 00 00 00 00 96` 表示帧号 1、偏移 0、整帧 38400 字节。本包携带 174 字节图像，下一包应为 `01 00 AE 00 00 96`。接收端按每次通知的实际长度减 6 计算载荷长度。

1. 从 `offset == 0` 开始一帧。刚订阅时可能先收到帧中间的包，等下一帧首包即可。
2. 仅追加帧号相同、`offset == 已缓存字节数` 的载荷。通知长度须大于 6，`total == 38400`，且 `offset + 载荷长度 <= total`。发现缺段或越界时丢弃半帧，遇到新首包重新组帧。
3. 连续收满 38400 字节后，将整帧按 160 × 120 RGB565 转成可显示的图像。断线时清空缓存。真机联调时可用已知红、蓝色块确认像素字节序。

iOS 工程中，在 `BLEProtocol.swift` 增加 VIDEO UUID，在 `BLEManager.swift` 的 `discoverCharacteristics` 列表加入 VIDEO，发现后调用 `setNotifyValue(true, for:)`。在 `didUpdateValueFor` 按 VIDEO UUID 将整条通知的 `Data` 送入上述组帧逻辑即可，无需向 RX 写启动命令。

## I2S 麦克风

沿用原脚本的 I2S0 接线。SCK 接 GPIO14，WS 接 GPIO21，SD 接 GPIO1。默认录制右声道，输出 16 kHz、16 位、单声道 PCM WAV。

```python
from demos import microphone
microphone.run()
```

默认录制 5 秒。串口应显示 WAV 校验通过及 160000 字节 PCM。把板端的 `recording.wav` 下载到电脑，播放确认能听见刚才的声音。如果麦克风配置为左声道，可用 `microphone.run(channel="left")`。

## LD2451 UART

项目实际接线为雷达 TX 接 GPIO48（板子 RX），雷达 RX 接 GPIO2（板子 TX），两端共地。UART1 使用 115200 8N1。独立示例默认使用的 GPIO18、17 已接摄像头，按项目接线运行时显式传入下方参数。

```python
from demos import lidar
lidar.verify_parser()
lidar.run(rx_pin=48, tx_pin=2)
```

第一步无需接雷达，用分段字节验证帧解析。第二步读取真实串口，观察经过雷达前方时的目标角度、距离、方向、速度和报警状态。按 Ctrl+C 结束并释放 UART。

## 通过 NavAid BLE 接收路线

```python
from demos import ble
nav = ble.run()
```

在 iPhone App 或 BLE 调试客户端连接 `NavAid`，向 RX 特征 `B1563454-43C7-4E07-AC64-5E5B8706901C` 写入完整导航 JSON。数据结构与[归档的 Wi-Fi 上传程序](archive/wifi_upload/esp32_record_upload.py)接收的结果一致，包括 `status`、`destination` 和 `route`。如果 App 使用现有后端，可读取 `GET /api/route` 的完整结果。用于联调的示例消息如下。

```json
{"status":"ok","destination":{"name":"图书馆"},"route":{"distance_m":120,"duration":"90s","steps":[{"instruction":"沿人行道直行","distance_m":120}]}}
```

将 JSON 序列化为单行 UTF-8，末尾追加一个 LF 字节 `0A`。按客户端允许的写入长度分包，按顺序写入 RX。默认每条 JSON 上限为 32 KiB。ESP32 收齐后会在串口显示目的地、总距离和逐步指令。ESP32 端只需建立 BLE 连接。

测试 TX 和 AUDIO 通知时，在客户端订阅相应特征，然后在板端执行以下命令。TX 会收到以 LF 结尾的 JSON。AUDIO 会收到 8 字节原始 PCM，内容为 `00 00 00 10 00 00 00 F0`。

```python
ble.send_test_json(nav)
ble.send_test_pcm(nav)
```

完成后调用 `nav.close()`。

## 归档的 Wi-Fi 录音上传

需要复现此方案时，在板端已有 `drivers/`、`navaid/` 的基础上，将 [archive/wifi_upload/](archive/wifi_upload/) 整个上传为板端 `/wifi_upload/`。

启动项目的语音导航后端，将 IP、端口、Wi-Fi 和 token 替换成实际配置。板子已连上 Wi-Fi 时可省略 `ssid` 和 `password`。token 对应后端的 `NAV_DEVICE_TOKEN`。

```python
from wifi_upload import record_upload
result = record_upload.run(
    "http://192.168.1.10:8000",
    ssid="你的 Wi-Fi",
    password="你的密码",
    token="",
)
```

调用后说出目的地，观察识别文字、导航状态及路线。需要补充起点时，传入 `location=(纬度, 经度)`。如板端另有 `route_speaker.py`，可传入 `speak=True` 播报结果。

## GC0308 摄像头

沿用 Freenove ESP32-S3 CAM 的接线和模式。摄像头示例需要固件提供支持 GC0308 的 `camera` 模块及 `camera.configure()`。先采集一帧，可选保存到板子。

```python
from demos import rgb565
rgb565.run("frame.rgb565")
```

串口应显示 160 × 120、38400 字节。RGB565 文件可下载到电脑，按该尺寸和像素格式查看。

也可以在 REPL 按 Ctrl+C 退出开机程序，单独验证 BLE 视频发送。运行以下命令后连接 `NavAid`，默认发送 10 帧。

```python
from demos import rgb565
rgb565.run_upload(frame_count=10)
```

串口会逐帧打印已提交给 BLE 的数量。使用 `frame_count=None` 可持续发送，按 Ctrl+C 结束。

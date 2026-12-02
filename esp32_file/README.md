# ESP32-S3 外设与联调示例

使用 Thonny 连接 ESP32-S3 的 MicroPython REPL。把下表右侧的模块上传到板子的根目录，并保留板端 `/demos/` 目录结构，包含 `__init__.py` 和要运行的示例文件。使用 Thonny Shell 或其他串口 REPL 执行下面的命令。各模块在调用函数时才启动外设。

| 示例 | 需要上传到板子根目录的模块 |
| --- | --- |
| `demos/ble.py` | `ble_test.py`、`navigation.py` |
| `demos/lidar.py` | `lidar.py` |
| `demos/microphone.py` | `microphone.py` |
| `demos/record_upload.py` | `esp32_record_upload.py`、`microphone.py`、`board_network.py`、`navigation.py` |
| `demos/rgb565.py` | `esp32_rgb565_stream.py`、`board_network.py` |

## I2S 麦克风

沿用原脚本的 I2S0 接线。SCK 接 GPIO14，WS 接 GPIO21，SD 接 GPIO1。默认录制右声道，输出 16 kHz、16 位、单声道 PCM WAV。

```python
from demos import microphone
microphone.run()
```

默认录制 5 秒。串口应显示 WAV 校验通过及 160000 字节 PCM。把板端的 `recording.wav` 下载到电脑，播放确认能听见刚才的声音。如果麦克风配置为左声道，可用 `microphone.run(channel="left")`。

## LD2451 UART

UART1 默认使用 115200 8N1。雷达 TX 接板子 RX GPIO18，雷达 RX 接板子 TX GPIO17，两端共地。摄像头也使用 GPIO17 和 GPIO18。请分开测试，采集画面前先断开这两个 GPIO 上的雷达连线。可通过 `lidar.run(rx_pin=..., tx_pin=...)` 改用其它可用引脚。

```python
from demos import lidar
lidar.verify_parser()
lidar.run()
```

第一步无需接雷达，用分段字节验证帧解析。第二步读取真实串口，观察经过雷达前方时的目标角度、距离、方向、速度和报警状态。按 Ctrl+C 结束并释放 UART。

## 通过 NavAid BLE 接收路线

```python
from demos import ble
nav = ble.run()
```

在 iPhone App 或 BLE 调试客户端连接 `NavAid`，向 RX 特征 `B1563454-43C7-4E07-AC64-5E5B8706901C` 写入完整导航 JSON。数据结构与 `esp32_record_upload.py` 接收的结果一致，包括 `status`、`destination` 和 `route`。如果 App 使用现有后端，可读取 `GET /api/route` 的完整结果。用于联调的示例消息如下。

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

## 录音上传与导航

启动项目的语音导航后端，将 IP、端口、Wi-Fi 和 token 替换成实际配置。板子已连上 Wi-Fi 时可省略 `ssid` 和 `password`。token 对应后端的 `NAV_DEVICE_TOKEN`。

```python
from demos import record_upload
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

启动项目的 RGB565 接收端后，用以下命令验证上传。填写接收端的 IP、端口和 token。默认上传 10 帧，等待服务端确认后结束。

```python
rgb565.run_upload(
    "192.168.1.10", 8000,
    ssid="你的 Wi-Fi",
    password="你的密码",
    token="接收端的 token",
)
```

串口应显示接收端已确认 10 帧。将 `frame_count=None` 传给 `run_upload` 可持续上传，按 Ctrl+C 结束。

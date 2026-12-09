# NavAid：盲人可穿戴导航助手

[English](README.md) | 中文

AIoT 课程项目。用户戴着一块 ESP32，按下按键（或在 App 里点「Say Destination」）说出目的地，系统用英文语音给出步行导航，同时提醒前方的行人、自行车、汽车等障碍物。

```
ESP32 ──蓝牙──▶ iPhone App ──HTTPS──▶ Google 地点搜索 + 路线
（麦克风、摄像头、雷达、  （iPhone GPS、语音识别、
 超声波、喇叭）           导航、YOLO、语音合成）
```

- **ESP32**：录下目的地，传 160×120 的视频，播放 iPhone 发来的语音；雷达或超声波发现很近的东西时，自己发出紧急提示。
- **iPhone App**：在手机上识别录音（Apple Speech，en-US），用 Google 找地点、规划步行路线，用 iPhone GPS 跟踪走到哪一步，用 YOLO 识别 ESP32 视频里的障碍物，再把导航指令和障碍物提醒合成英文语音，发给 ESP32 的喇叭。优先级：ESP32 紧急提示 > 路线 > 障碍物提醒。

## 文件夹

| 文件夹 | 内容 |
|---|---|
| `app/` | iPhone App（SwiftUI，iOS 17）。打开后直接进入 Real Mode（真实模式），Test Mode（测试模式）藏在 Settings 里；Mac 上的测试在 `app/Tests/` |
| `esp32_file/` | ESP32 程序（MicroPython），说明见 `esp32_file/README.md`。`esp32_file/host/` 是在电脑上运行的雷达危险等级模型脚本，把 `model.pth` 放进去（不在 git 里） |
| `docs/ble_protocol.md` | ESP32 和 iPhone 之间的蓝牙协议 |
| `docs/WORKLOG.md` | 工作记录、测试结果和待办 |
| `legacy/cloud/` | 以前的云端网站（FastAPI、faster-whisper、Cloud Run），已经不用 |

## 安装

```bash
conda create -n AIoT python=3.10
conda activate AIoT
pip install -r requirements.txt
```

还需要一个 Google Maps API Key（要打开 Places API (New) 和 Routes API），填在 App 的 Settings 里，只存在手机上。**不要提交到 git**，队友之间私下传。

## 运行 iPhone App

1. 生成 YOLO 模型（只需要一次，约 18 MB，不在 git 里）：
   ```bash
   python app/export_yolo.py
   ```
2. 用 Xcode 打开 `app/NavAid.xcodeproj`，选你的 iPhone，按 ⌘R。
3. App 右上角「Settings」里填 Google API Key。
4. App 打开后直接进入 Real Mode，需要真的 ESP32 和真的 iPhone。「Test Mode」藏在右上角齿轮 Settings → Test Mode 里：可以手动输入目的地、使用 Xcode 的模拟位置、选择或断开 ESP32、查看记录；离开后 App 回到 Real Mode。以前的模拟 ESP32 放在 `legacy/app/simulation/`，不再编译进 App。

一块 ESP32 同一时间只能连一台手机。要换人用时，打开 Settings → Test Mode，点「Disconnect (let a teammate use it)」。

## 测试

```bash
PYTHON=$(which python) app/Tests/run_tests.sh
```

先在 Mac 上测 App 的导航、语音和障碍物提醒，再把录下的蓝牙数据交给真正的固件代码回放（`esp32_file/tests/`）。测试用假的 Google 数据，不需要 API Key、iPhone 和 ESP32。

## 注意

这是课程原型，不能单独依靠它来判断能不能过马路。

# NavAid：盲人可穿戴导航助手

[English](README.md) | 中文

AIoT 课程项目。用户戴着一块 ESP32，按下按键说出目的地，系统给出中文步行导航指令，同时识别前方的行人、车辆等障碍物。

```
ESP32 ──蓝牙──▶ iPhone App ──HTTP──▶ 云端网站
（麦克风、摄像头、     （转发、手机 GPS、     （语音识别、Google 地点搜索、
 雷达、喇叭）           YOLO 障碍物识别）      步行路线、导航进度）
```

- **ESP32**：只当传感器。录音、拍照，通过蓝牙发给 iPhone；收到指令后提示用户。
- **iPhone App**：用手机 GPS 定位，把录音和位置转发给云端，把导航指令发回 ESP32；照片在手机上用 YOLO 识别障碍物，不经过云端。
- **云端**：语音转文字 → 找到目的地 → 规划步行路线 → 根据实时位置给出下一步指令。

## 文件夹

| 文件夹 | 内容 |
|---|---|
| `app/` | iPhone App（SwiftUI，iOS 17）。有 Real Mode（真实模式）和 Test Mode（测试模式） |
| `server/` | 云端网站（FastAPI） |
| `voice_recognized/` | 语音识别（faster-whisper）、Google 地点搜索和路线、导航进度 |
| `esp32_file/` | ESP32 程序（MicroPython），说明见 `esp32_file/README.md` |
| `docs/ble_protocol.md` | ESP32 和 iPhone 之间的蓝牙协议 |
| `deploy/`、`Dockerfile` | 部署到 Google Cloud Run |

## 安装

```bash
conda create -n AIoT python=3.10
conda activate AIoT
pip install -r requirements.txt
```

还需要一个 Google Maps API Key（要打开 Places API (New) 和 Routes API）。放在 `voice_recognized/api.txt`，**不要提交到 git**，队友之间私下传。

## 运行云端

```bash
export GOOGLE_MAPS_API_KEY=$(cat voice_recognized/api.txt)
python server/app.py
```

- 默认端口 8000。浏览器打开 http://127.0.0.1:8000/docs 可以直接测试每个接口。
- 不用录音，直接给目的地：`python server/app.py --text "Butler Library"`
- 改成英文指令：`--language en-US`
- 设置设备密码：先 `export NAV_DEVICE_TOKEN=...`，App 的 Settings 里填同一个密码。

## 运行 iPhone App

1. 生成 YOLO 模型（只需要一次，约 18 MB，不在 git 里）：
   ```bash
   python app/export_yolo.py
   ```
2. 用 Xcode 打开 `app/NavAid.xcodeproj`，选你的 iPhone，按 ⌘R。
3. App 右上角「Settings」里填服务器地址：
   - 模拟器：`http://127.0.0.1:8000`
   - 真 iPhone：电脑的局域网 IP，例如 `http://10.206.13.1:8000`（手机和电脑要在同一个 Wi-Fi）
4. App 需要真的 ESP32 和真的 iPhone。以前的模拟 ESP32 放在 `app/legacy/simulation/`，不再编译进 App。「Test Mode」里仍然可以手动输入目的地。

一块 ESP32 同一时间只能连一台手机。要换人用时，在 App 里点「Disconnect (let a teammate use it)」。

## 测试

```bash
pytest server voice_recognized
```

测试用假的 Google 接口，不需要 API Key，也不花钱。

## 部署到 Google Cloud Run

需要先安装 gcloud 并登录，然后：

```bash
./deploy/cloudrun.sh
```

第一次运行会生成 `deploy/env.yaml`（API Key 和设备密码，不会提交到 git）。

## 注意

这是课程原型，不能单独依靠它来判断能不能过马路。

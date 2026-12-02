// NavAid 蓝牙测试固件（Adafruit ESP32 Feather V2），用来在正式固件完成前测试 iPhone App。
// 协议见 docs/ble_protocol.md。编译前先运行 make_test_audio.py 和 make_test_image.py，
// 生成 test_audio.h 和 test_image.h。

#include <BLE2902.h>
#include <BLEDevice.h>
#include <BLEServer.h>

#include "test_audio.h"
#include "test_image.h"

#define SERVICE_UUID "eca0d6ce-14ec-4ee6-8a95-332aff8b42d4"
#define TX_UUID      "81e9e9b4-88ee-46f0-bb3f-bb276bbb7939"  // ESP32 → iPhone：JSON（notify）
#define AUDIO_UUID   "72af6ddf-3a78-489a-8d63-d5432587e214"  // ESP32 → iPhone：PCM 录音（notify）
#define IMAGE_UUID   "d76f0b2a-b88f-42e8-9b21-169587f99864"  // ESP32 → iPhone：JPEG 照片（notify）
#define RX_UUID      "b1563454-43c7-4e07-ac64-5e5b8706901c"  // iPhone → ESP32：JSON（write）

// 板子上的 SW38 按键，按下是 LOW。如果没按也一直触发，把它改成 false，只用串口输入 a
const bool USE_BUTTON = true;
const int BUTTON_PIN = 38;

const size_t CHUNK = 180;                 // 每次 notify 最多 180 字节（iPhone 的 MTU 一般是 185）
const unsigned long GPS_EVERY_MS = 2000;

// 假的步行：116th St & Broadway → Butler Library 门口，40 次 × 2 秒走完
const double START_LAT = 40.807500, START_LNG = -73.962600;
const double END_LAT = 40.806450, END_LNG = -73.963150;
const int WALK_STEPS = 40;

BLECharacteristic *txChar;
BLECharacteristic *audioChar;
BLECharacteristic *imageChar;
volatile bool connected = false;
bool walking = false;
int walkStep = 0;
unsigned long lastGps = 0;
unsigned long lastAudio = 0;
String rxLine;

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer *server) override {
    connected = true;
    Serial.println("[ble] iPhone 已连接");
  }
  void onDisconnect(BLEServer *server) override {
    connected = false;
    Serial.println("[ble] iPhone 已断开，重新广播");
    BLEDevice::startAdvertising();
  }
};

// iPhone 发来的消息可能被拆成好几块，拼到 \n 为止再打印
class RxCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic *characteristic) override {
    auto value = characteristic->getValue();  // 2.x 是 std::string，3.x 是 String
    for (size_t i = 0; i < value.length(); i++) {
      char ch = value[i];
      if (ch == '\n') {
        Serial.print("[收到] ");
        Serial.println(rxLine);
        rxLine = "";
      } else if (rxLine.length() < 1024) {
        rxLine += ch;
      }
    }
  }
};

void notifyChunks(BLECharacteristic *characteristic, const uint8_t *data, size_t len, unsigned long gapMs) {
  for (size_t i = 0; i < len && connected; i += CHUNK) {
    size_t n = (len - i < CHUNK) ? len - i : CHUNK;
    characteristic->setValue((uint8_t *)data + i, n);
    characteristic->notify();
    delay(gapMs);  // 给蓝牙协议栈留时间，发太快会丢数据
  }
}

void sendLine(const String &json) {
  String line = json + "\n";
  notifyChunks(txChar, (const uint8_t *)line.c_str(), line.length(), 5);
  Serial.print("[发出] ");
  Serial.println(json);
}

void sendGps() {
  double f = walking ? (double)min(walkStep, WALK_STEPS) / WALK_STEPS : 0.0;
  char msg[80];
  snprintf(msg, sizeof msg, "{\"t\":\"gps\",\"lat\":%.6f,\"lng\":%.6f}",
           START_LAT + (END_LAT - START_LAT) * f, START_LNG + (END_LNG - START_LNG) * f);
  sendLine(msg);
  if (walking && walkStep < WALK_STEPS) walkStep++;
}

void sendTestAudio() {
  char head[120];
  snprintf(head, sizeof head, "{\"t\":\"audio_start\",\"rate\":16000,\"bits\":16,\"ch\":1,\"bytes\":%u}",
           (unsigned)TEST_AUDIO_LEN);
  sendLine(head);
  unsigned long t0 = millis();
  notifyChunks(audioChar, TEST_AUDIO, TEST_AUDIO_LEN, 10);
  sendLine("{\"t\":\"audio_end\"}");
  Serial.printf("[录音] 发送 %u 字节，用时 %.1f 秒\n", (unsigned)TEST_AUDIO_LEN, (millis() - t0) / 1000.0);
  // 设置目的地以后开始"走路"
  walking = true;
  walkStep = 0;
}

// 模拟摄像头拍一张照片：img_start → JPEG 数据块 → img_end，iPhone 收到后用 YOLO 识别
void sendTestImage() {
  char head[60];
  snprintf(head, sizeof head, "{\"t\":\"img_start\",\"bytes\":%u}", (unsigned)TEST_IMAGE_LEN);
  sendLine(head);
  unsigned long t0 = millis();
  notifyChunks(imageChar, TEST_IMAGE, TEST_IMAGE_LEN, 10);
  sendLine("{\"t\":\"img_end\"}");
  Serial.printf("[照片] 发送 %u 字节，用时 %.1f 秒\n", (unsigned)TEST_IMAGE_LEN, (millis() - t0) / 1000.0);
}

void setup() {
  Serial.begin(115200);
  if (USE_BUTTON) pinMode(BUTTON_PIN, INPUT);  // GPIO38 只能输入，没有内部上拉

  // 每块板子名字不同（NavAid- + 芯片地址后 4 位），队友在 App 里能分清哪块是自己的
  uint64_t mac = ESP.getEfuseMac();
  char deviceName[16];
  snprintf(deviceName, sizeof deviceName, "NavAid-%04X", (unsigned)((mac >> 32) & 0xFFFF));
  BLEDevice::init(deviceName);
  Serial.printf("[ble] 设备名：%s\n", deviceName);
  BLEDevice::setMTU(517);
  BLEServer *server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  BLEService *service = server->createService(SERVICE_UUID);
  txChar = service->createCharacteristic(TX_UUID, BLECharacteristic::PROPERTY_NOTIFY);
  txChar->addDescriptor(new BLE2902());
  audioChar = service->createCharacteristic(AUDIO_UUID, BLECharacteristic::PROPERTY_NOTIFY);
  audioChar->addDescriptor(new BLE2902());
  imageChar = service->createCharacteristic(IMAGE_UUID, BLECharacteristic::PROPERTY_NOTIFY);
  imageChar->addDescriptor(new BLE2902());
  BLECharacteristic *rx = service->createCharacteristic(
      RX_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR);
  rx->setCallbacks(new RxCallbacks());
  service->start();

  // 服务 UUID 必须放在广播包里，iPhone 在后台才能找到设备；名字放在扫描响应里
  BLEAdvertising *adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->setScanResponse(true);
  adv->setMinPreferred(0x06);  // 帮助 iPhone 稳定连接
  adv->setMaxPreferred(0x12);
  BLEDevice::startAdvertising();

  Serial.println("[ble] 正在广播，打开 iPhone App，在「选择设备」里选这个名字");
  Serial.println("按 SW38 按键或在串口输入 a：发送测试录音");
  Serial.println("在串口输入 p：发送测试照片");
}

void loop() {
  if (connected && millis() - lastGps >= GPS_EVERY_MS) {
    lastGps = millis();
    sendGps();
  }

  int key = Serial.available() ? tolower(Serial.read()) : -1;
  if (key == 'p') {
    if (connected) {
      sendTestImage();
    } else {
      Serial.println("还没有连接 iPhone");
    }
  }

  bool pressed = USE_BUTTON && digitalRead(BUTTON_PIN) == LOW;
  bool typed = key == 'a';
  if ((pressed || typed) && millis() - lastAudio > 5000) {
    lastAudio = millis();
    if (connected) {
      sendTestAudio();
    } else {
      Serial.println("还没有连接 iPhone");
    }
  }
  delay(20);
}

"""验证通过 NavAid BLE 接收完整导航结果及发送通知。"""

from navaid.ble import NavAidBLE


def run():
    """启动服务。收到路线后，在串口打印目的地和分步指令。"""
    return NavAidBLE()


def send_test_json(nav):
    nav.send_json({"t": "demo", "message": "ESP32-S3 JSON 通知"})


def send_test_pcm(nav):
    # 四个 int16 小端样本：0、4096、0、-4096。
    nav.send_pcm(b"\x00\x00\x00\x10\x00\x00\x00\xf0")

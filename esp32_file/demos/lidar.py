"""Validate LD2451 frame parsing and live UART data."""

from drivers import lidar


def verify_parser():
    """Validate resynchronization and target fields with chunked input; no radar is required."""
    parser = lidar.LidarParser()
    payload = bytes((1, 1, 118, 6, 1, 18, 85))
    frame = lidar.HEADER + bytes((len(payload), 0)) + payload + lidar.TAIL
    assert parser.feed(b"noise" + frame[:2]) == []
    assert parser.feed(frame[2:7]) == []
    reports = parser.feed(frame[7:])
    assert reports == [{
        "target_count": 1,
        "alarm": True,
        "targets": [{
            "angle_deg": -10, "distance_m": 6, "approaching": True,
            "speed_kmh": 18, "snr": 85,
        }],
    }]
    print("LD2451 分段解析通过")


def print_report(report):
    if not report["target_count"]:
        print("当前无目标")
        return
    print("目标数量", report["target_count"], "靠近报警", report["alarm"])
    for index, target in enumerate(report["targets"], 1):
        direction = "靠近" if target["approaching"] else "远离"
        print("目标{} 角度={}° 距离={}m 方向={} 速度={}km/h SNR={}".format(
            index, target["angle_deg"], target["distance_m"], direction,
            target["speed_kmh"], target["snr"],
        ))


def run(rx_pin=18, tx_pin=17):
    print("等待 LD2451 上报，按 Ctrl+C 停止")
    lidar.monitor(print_report, rx_pin=rx_pin, tx_pin=tx_pin)

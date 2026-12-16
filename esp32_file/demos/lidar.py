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
    print("LD2451 fragmented parsing passed")


def print_report(report):
    if not report["target_count"]:
        print("No targets")
        return
    print("Targets", report["target_count"], "approach alarm", report["alarm"])
    for index, target in enumerate(report["targets"], 1):
        direction = "approaching" if target["approaching"] else "moving away"
        print("Target {} angle={}° distance={}m direction={} speed={}km/h SNR={}".format(
            index, target["angle_deg"], target["distance_m"], direction,
            target["speed_kmh"], target["snr"],
        ))


def run(rx_pin=18, tx_pin=17):
    print("Waiting for LD2451 reports. Press Ctrl+C to stop")
    lidar.monitor(print_report, rx_pin=rx_pin, tx_pin=tx_pin)

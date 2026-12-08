"""Combined ESP32-S3 radar and dual-ultrasonic test. Run run() on the board; press Ctrl+C to stop."""

import time

from risk.inference import LEVELS, MAX_AGE_MS, MODEL_WEIGHTS_PATH, load_layers, radar_levels, ultrasonic_level


def run(near_cm=30, caution_cm=80, weights=MODEL_WEIGHTS_PATH):
    from drivers.lidar import LidarParser, open_uart, read_reports
    from drivers.ultrasonic import MIN_INTERVAL_MS, open_sensors, read_distance_cm

    if not 0 < near_cm < caution_cm:
        raise ValueError("需要 0 < near_cm < caution_cm")
    layers = load_layers(weights)
    sensors = open_sensors()
    parser = LidarParser()
    distances = [None, None]
    samples = ["等待测距", "等待测距"]
    sensor = 0
    network = radar = -1
    last_frame = None
    count = 0
    last_ping = time.ticks_ms()
    uart = open_uart(rx_pin=48, tx_pin=2)
    try:
        print("联测已启动，超声波紧急阈值 {} cm，中等阈值 {} cm".format(near_cm, caution_cm))
        while True:
            reports = read_reports(uart, parser)
            if reports:
                report = reports[-1]
                last_frame = time.ticks_ms()
                count = report["target_count"]
                network, radar = radar_levels(layers, report["targets"])

            if time.ticks_diff(time.ticks_ms(), last_ping) >= MIN_INTERVAL_MS:
                last_ping = time.ticks_ms()
                try:
                    cm, error = read_distance_cm(*sensors[sensor])
                except OSError as exc:
                    cm, error = None, str(exc)
                distances[sensor] = cm
                samples[sensor] = error if cm is None else "{} cm".format(cm)
                if sensor == 0:
                    first_sample = last_ping
                sensor = 1 - sensor
                if sensor == 0:                  # Measure once with each sensor and print the results for this cycle.
                    now = time.ticks_ms()
                    if time.ticks_diff(now, first_sample) > MAX_AGE_MS:
                        distances[0], samples[0] = None, "读数已过期"
                    if last_frame is None or time.ticks_diff(now, last_frame) > MAX_AGE_MS:
                        network = radar = -1
                        radar_status = "无新帧"
                    else:
                        radar_status = "{} 个目标".format(count)
                    ultra = ultrasonic_level(distances, near_cm, caution_cm)
                    hint = LEVELS[ultra] if ultra >= 0 else "无近距提示"
                    print("LD2451 {} | 网络 {} | 雷达 {} | 超声1 {} / 超声2 {} | 超声 {} | 综合 {}".format(
                        radar_status, LEVELS[network], LEVELS[radar], samples[0],
                        samples[1], hint, LEVELS[max(radar, ultra)]))
            time.sleep_ms(5)
    finally:
        uart.deinit()


if __name__ == "__main__":
    run()

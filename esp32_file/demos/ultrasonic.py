"""HC-SR04 双探头串口测距测试。"""

import time
from drivers.ultrasonic import MIN_INTERVAL_MS, PIN_PAIRS, open_sensors, read_distance_cm


def measure(trig, echo):
    distance, error = read_distance_cm(trig, echo)
    return error or "{:.1f} cm".format(distance)


def run(rounds=10, pin_pairs=PIN_PAIRS):
    """每只探头传一对 (TRIG, ECHO) 引脚，按顺序触发，ECHO 需降至 3.3V。"""
    sensors = open_sensors(pin_pairs)
    time.sleep_ms(MIN_INTERVAL_MS)
    for index in range(rounds):
        results = []
        for number, (trig, echo) in enumerate(sensors, 1):
            results.append("{}号 {}".format(number, measure(trig, echo)))
            time.sleep_ms(MIN_INTERVAL_MS)
        print("第 {} 轮  {}".format(index + 1, "  |  ".join(results)))


if __name__ == "__main__":
    run()

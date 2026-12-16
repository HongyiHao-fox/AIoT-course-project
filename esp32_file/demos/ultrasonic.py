"""Serial distance test for two HC-SR04 sensors."""

import time
from drivers.ultrasonic import MIN_INTERVAL_MS, PIN_PAIRS, open_sensors, read_distance_cm


def measure(trig, echo):
    distance, error = read_distance_cm(trig, echo)
    return error or "{:.1f} cm".format(distance)


def run(rounds=10, pin_pairs=PIN_PAIRS):
    """Pass (TRIG, ECHO) pins for each sensor; trigger them sequentially and level-shift ECHO to 3.3 V."""
    sensors = open_sensors(pin_pairs)
    time.sleep_ms(MIN_INTERVAL_MS)
    for index in range(rounds):
        results = []
        for number, (trig, echo) in enumerate(sensors, 1):
            results.append("#{} {}".format(number, measure(trig, echo)))
            time.sleep_ms(MIN_INTERVAL_MS)
        print("Round {}  {}".format(index + 1, "  |  ".join(results)))


if __name__ == "__main__":
    run()

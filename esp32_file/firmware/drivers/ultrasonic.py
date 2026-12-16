"""HC-SR04 pin initialization and single distance measurement."""

import time
from machine import Pin, time_pulse_us

PIN_PAIRS = ((3, 19), (45, 46))  # Ordered by sensor 1 and sensor 2; each pair is (TRIG, ECHO).
MIN_INTERVAL_MS = 65


def open_sensors(pin_pairs=PIN_PAIRS):
    sensors = []
    for trig_pin, echo_pin in pin_pairs:
        trig = Pin(trig_pin, Pin.OUT, value=0)
        echo = Pin(echo_pin, Pin.IN, Pin.PULL_DOWN)
        sensors.append((trig, echo))
    return sensors


def read_distance_cm(trig, echo):
    """Return (distance in cm, None) or (None, reason); wait at least 65 ms between triggers."""
    if echo.value():
        return None, "ECHO was already high before the trigger"
    try:
        trig.on()
        time.sleep_us(10)
    finally:
        trig.off()

    pulse_us = time_pulse_us(echo, 1, 30000)
    if pulse_us == -2:
        return None, "timeout, no echo received"
    if pulse_us == -1:
        return None, "timeout, ECHO stayed high"
    distance = pulse_us / 58.0
    if not 2 <= distance <= 400:
        return None, "outside the 2–400 cm range"
    return round(distance, 1), None

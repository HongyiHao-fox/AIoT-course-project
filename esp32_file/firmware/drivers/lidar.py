"""UART reception and frame parsing for the LD2451."""

import time

HEADER = b"\xF4\xF3\xF2\xF1"
TAIL = b"\xF8\xF7\xF6\xF5"
MAX_PAYLOAD = 128


def parse_payload(payload):
    """Return a target report, or None if the payload length is invalid."""
    if not payload:
        return {"target_count": 0, "alarm": False, "targets": []}
    if len(payload) < 2:
        return None

    target_count = payload[0]
    if len(payload) < 2 + target_count * 5:
        return None

    targets = []
    for offset in range(2, 2 + target_count * 5, 5):
        targets.append({
            "angle_deg": payload[offset] - 0x80,
            "distance_m": payload[offset + 1],
            "approaching": payload[offset + 2] == 1,
            "speed_kmh": payload[offset + 3],
            "snr": payload[offset + 4],
        })
    return {"target_count": target_count, "alarm": bool(payload[1]), "targets": targets}


class LidarParser:
    """Store incomplete frames from one serial port."""

    def __init__(self):
        self.buffer = b""

    def feed(self, data):
        """Process a batch of serial bytes and return the valid reports completed in it."""
        self.buffer += bytes(data)
        reports = []
        while True:
            start = self.buffer.find(HEADER)
            if start < 0:
                # The frame header may span two UART reads.
                self.buffer = self.buffer[-(len(HEADER) - 1):]
                return reports
            if start:
                self.buffer = self.buffer[start:]
            if len(self.buffer) < 6:
                return reports

            payload_length = self.buffer[4] | (self.buffer[5] << 8)
            if payload_length > MAX_PAYLOAD:
                self.buffer = self.buffer[1:]
                continue

            end = 6 + payload_length
            frame_end = end + len(TAIL)
            if len(self.buffer) < frame_end:
                return reports
            if self.buffer[end:frame_end] != TAIL:
                self.buffer = self.buffer[1:]
                continue

            report = parse_payload(self.buffer[6:end])
            self.buffer = self.buffer[frame_end:]
            if report is not None:
                reports.append(report)


def open_uart(uart_id=1, rx_pin=18, tx_pin=17, baudrate=115200):
    """Open the LD2451 serial port; the caller must release it when finished."""
    from machine import Pin, UART

    return UART(uart_id, baudrate=baudrate, bits=8, parity=None, stop=1,
                rx=Pin(rx_pin), tx=Pin(tx_pin))


def read_reports(uart, parser):
    """Read currently available data and parse it into reports."""
    available = uart.any()
    if not available:
        return []
    data = uart.read(min(available, 256))
    return parser.feed(data) if data else []


def monitor(on_report, *, uart_id=1, rx_pin=18, tx_pin=17, baudrate=115200):
    """Poll the serial port, pass each valid report to the callback, and release UART on exit."""
    parser = LidarParser()
    uart = open_uart(uart_id, rx_pin, tx_pin, baudrate)
    try:
        while True:
            for report in read_reports(uart, parser):
                on_report(report)
            time.sleep_ms(10)
    finally:
        uart.deinit()

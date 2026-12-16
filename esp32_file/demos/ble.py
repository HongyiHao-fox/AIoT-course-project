"""Validate receiving complete navigation results and sending notifications over NavAid BLE."""

from navaid.ble import NavAidBLE


def run():
    """Start the service and print the destination and each route instruction when received."""
    return NavAidBLE()


def send_test_json(nav):
    nav.send_json({"t": "demo", "message": "ESP32-S3 JSON notification"})


def send_test_pcm(nav):
    # Four little-endian int16 samples: 0, 4096, 0, -4096.
    nav.send_pcm(b"\x00\x00\x00\x10\x00\x00\x00\xf0")

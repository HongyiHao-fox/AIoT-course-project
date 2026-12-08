"""Upload a recording and print the recognized text and navigation result to the serial console."""

from wifi_upload.esp32_record_upload import record_and_upload
from navaid.navigation import print_navigation


def run(server, *, ssid=None, password="", token="", location=None,
        seconds=5, channel="right", speak=False):
    result = record_and_upload(
        server, ssid=ssid, password=password, token=token, location=location,
        seconds=seconds, channel=channel,
    )
    print_navigation(result)
    if speak:
        from route_speaker import speak_navigation
        speak_navigation(result)
    return result

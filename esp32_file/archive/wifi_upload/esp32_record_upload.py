"""Upload a WAV file to the navigation service, optionally including the starting location."""

import json
import os

from wifi_upload.board_network import connect_wifi, open_connection, read_body, read_headers, send_all
from drivers.microphone import record_wav
from navaid.navigation import print_navigation


def wav_chunks(wav):
    while True:
        chunk = wav.read(2048)
        if not chunk:
            return
        yield chunk


def post_json(server, path, headers, data):
    scheme, _, address = server.rstrip("/").partition("://")
    if scheme != "http" or not address or "/" in address:
        raise ValueError("server 格式为 http://主机:端口")
    host, _, port = address.partition(":")

    lines = [
        "POST {} HTTP/1.1".format(path),
        "Host: {}".format(address),
        "Connection: close",
    ]
    for key, value in headers.items():
        lines.append("{}: {}".format(key, value))
    request = ("\r\n".join(lines) + "\r\n\r\n").encode("utf-8")

    conn = open_connection(host, int(port) if port else 80, timeout=120)
    try:
        send_all(conn, request)
        for chunk in data:
            send_all(conn, chunk)

        status, response_headers = read_headers(conn)
        length = response_headers.get(b"content-length")
        if length is None:
            raise OSError("{} 响应缺少 Content-Length".format(path))
        payload = bytes(read_body(conn, int(length))).decode("utf-8")
        if status != 200:
            raise OSError("{} HTTP {} {}".format(path, status, payload))
        return json.loads(payload)
    finally:
        conn.close()


def upload_wav(server, wav_path, *, token="", location=None):
    """Upload an existing WAV and return recognition results or a route; location is a (latitude, longitude) pair."""
    auth = {"X-Device-Token": token} if token else {}
    headers = auth.copy()
    headers["Content-Type"] = "audio/wav"
    headers["Content-Length"] = str(os.stat(wav_path)[6])

    with open(wav_path, "rb") as wav:
        result = post_json(server, "/api/destination/audio", headers, wav_chunks(wav))

    if result.get("status") == "waiting_for_gps" and location is not None:
        lat, lng = location
        body = json.dumps({"lat": lat, "lng": lng}).encode("utf-8")
        auth["Content-Type"] = "application/json"
        auth["Content-Length"] = str(len(body))
        route_result = post_json(server, "/api/location", auth, (body,))
        if "asr" in result and not route_result.get("asr"):
            route_result["asr"] = result["asr"]
        return route_result

    return result


def record_and_upload(server, *, ssid=None, password="", token="", location=None,
                      wav_path="recording.wav", seconds=5, channel="right"):
    """Connect to Wi-Fi, record audio, upload it, and return the server response."""
    connect_wifi(ssid, password)
    print("开始录音，请说出目的地")
    record_wav(wav_path, seconds=seconds, channel=channel)
    print("正在上传录音", wav_path)
    return upload_wav(server, wav_path, token=token, location=location)

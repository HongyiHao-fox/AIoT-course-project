"""ESP32 Wi-Fi 及两个上传模块共用的 HTTP 流操作。"""

import time


def connect_wifi(ssid=None, password="", timeout_ms=20000):
    """复用已连接的 Wi-Fi，或连接指定 SSID，返回 WLAN。"""
    import network

    wlan = network.WLAN(network.STA_IF)
    wlan.active(True)
    if wlan.isconnected():
        return wlan
    if not ssid:
        raise ValueError("请提供 Wi-Fi SSID，或先让开发板连接 Wi-Fi")

    wlan.connect(ssid, password)
    deadline = time.ticks_add(time.ticks_ms(), timeout_ms)
    while not wlan.isconnected():
        if time.ticks_diff(deadline, time.ticks_ms()) <= 0:
            raise OSError("Wi-Fi 连接超时")
        time.sleep_ms(250)
    return wlan


def open_connection(host, port, timeout, use_tls=False):
    import socket

    family, socktype, protocol, _, address = socket.getaddrinfo(
        host, port, 0, socket.SOCK_STREAM
    )[0]
    connection = socket.socket(family, socktype, protocol)
    try:
        connection.settimeout(timeout)
        connection.connect(address)
        if use_tls:
            import ssl
            return ssl.wrap_socket(connection, server_hostname=host)
        return connection
    except Exception:
        connection.close()
        raise


def send_all(connection, data):
    view = memoryview(data)
    while view:
        sent = connection.write(view)
        if not sent:
            raise OSError("HTTP 数据发送不完整")
        view = view[sent:]


def read_headers(connection):
    status = (connection.readline() or b"").split()
    if len(status) < 2 or not status[0].startswith(b"HTTP/"):
        raise OSError("服务器未返回有效的 HTTP 状态行")

    headers = {}
    while True:
        line = connection.readline()
        if not line:
            raise OSError("HTTP 响应头不完整")
        if line == b"\r\n":
            return int(status[1]), headers
        name, _, value = line.partition(b":")
        headers[name.lower()] = value.strip()


def read_body(connection, length, *, discard=False):
    """按 Content-Length 读完整的响应体，可逐块丢弃。"""
    if length < 0:
        raise OSError("HTTP 响应长度无效")
    payload = bytearray() if not discard else None
    while length:
        chunk = connection.read(min(length, 2048))
        if not chunk:
            raise OSError("HTTP 响应体不完整")
        if payload is not None:
            payload.extend(chunk)
        length -= len(chunk)
    return payload

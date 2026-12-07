"""NavAid BLE 服务，分别发送 JSON、16 位 PCM 和 RGB565 图像通知。"""

import errno
import json
import struct
import time

from navaid.navigation import print_navigation
from navaid.speaker_stream import SpeakerStream

SERVICE = "ECA0D6CE-14EC-4EE6-8A95-332AFF8B42D4"
TX = "81E9E9B4-88EE-46F0-BB3F-BB276BBB7939"
AUDIO = "72AF6DDF-3A78-489A-8D63-D5432587E214"
RX = "B1563454-43C7-4E07-AC64-5E5B8706901C"
VIDEO = "67B1D4F3-E28C-48B6-9C13-4D96B137F470"
SPEAKER = "1314016D-65DB-4D72-929F-119DEE8B1BEA"

IRQ_CONNECT = 1
IRQ_DISCONNECT = 2
IRQ_WRITE = 3
IRQ_MTU_EXCHANGED = 21

RX_BUFFER_BYTES = 4096
RX_LIMIT = 32 * 1024
MAX_NOTIFY = 180
CHUNK_DELAY_MS = 5
NOTIFY_RETRIES = 6
NOTIFY_RETRY_MS = 15
DISCONNECT_TIMEOUT_MS = 1000


def _print_received(message):
    # App 消息带 "t"，nav.route 是路线编号。旧版云端结果没有 "t"，route 是路线详情。
    if isinstance(message, dict) and "t" not in message and ("route" in message or "status" in message):
        try:
            print_navigation(message)
        except (AttributeError, KeyError, TypeError) as error:
            print("收到的导航 JSON 字段无效", error)
    else:
        print("收到 BLE JSON", message)


class NavAidBLE:
    def __init__(self, on_navigation=None, *, rx_limit=RX_LIMIT):
        if rx_limit <= 0:
            raise ValueError("rx_limit 必须大于 0")

        import bluetooth

        self.on_navigation = _print_received if on_navigation is None else on_navigation
        self.rx_limit = rx_limit
        self.conn = None
        self.closing = False
        self.session = 0
        self.incomplete_tx_session = None
        self.mtu = 23
        self.rx_line = bytearray()
        self.speech = None
        self.hello_pending = False  # App 发来 hello，主循环负责回复
        self.record_pending = False  # App 发来 record，主循环当成按了一次录音键

        self.ble = bluetooth.BLE()
        self.ble.active(True)
        try:
            self.ble.config(gap_name="NavAid", mtu=185)

            characteristics = (
                (bluetooth.UUID(TX), bluetooth.FLAG_NOTIFY),
                (bluetooth.UUID(AUDIO), bluetooth.FLAG_NOTIFY),
                (bluetooth.UUID(RX), bluetooth.FLAG_WRITE | bluetooth.FLAG_WRITE_NO_RESPONSE),
                (bluetooth.UUID(VIDEO), bluetooth.FLAG_NOTIFY),
                (bluetooth.UUID(SPEAKER), bluetooth.FLAG_WRITE | bluetooth.FLAG_WRITE_NO_RESPONSE),
            )
            ((self.tx, self.audio, self.rx, self.video, self.speaker),) = self.ble.gatts_register_services(
                ((bluetooth.UUID(SERVICE), characteristics),)
            )

            # 连续写入时先追加。gatts_read() 读出并清空这一级缓冲。
            self.ble.gatts_set_buffer(self.rx, RX_BUFFER_BYTES, True)
            self.ble.gatts_set_buffer(self.speaker, 1024, True)

            # 主广播包共 29 字节。0x07 表示完整的 128 位服务 UUID 列表。
            self.adv = (
                b"\x02\x01\x06"
                + b"\x11\x07" + bytes(bluetooth.UUID(SERVICE))
                + b"\x07\x09NavAid"
            )
            self.ble.irq(self._irq)
            self._advertise()
        except Exception:
            self.close()
            raise

    def close(self):
        """停止广播、断开连接并释放 BLE。"""
        self.closing = True
        try:
            conn = self.conn
            if conn is not None:
                print("正在断开 BLE 连接")
                if self.ble.gap_disconnect(conn):
                    started = time.ticks_ms()
                    while self.conn == conn:
                        if time.ticks_diff(time.ticks_ms(), started) >= DISCONNECT_TIMEOUT_MS:
                            print("BLE 断连事件等待超时")
                            break
                        time.sleep_ms(10)
        finally:
            self.ble.irq(None)
            self.conn = None
            self.rx_line = bytearray()
            self.speech = None
            print("正在关闭 BLE 协议栈")
            self.ble.active(False)

    def _advertise(self):
        self.ble.gap_advertise(100_000, adv_data=self.adv)
        print("NavAid 正在广播，请打开 iPhone App")

    def _irq(self, event, data):
        if self.closing:
            if event == IRQ_DISCONNECT and data[0] == self.conn:
                self.conn = None
            return
        if event == IRQ_CONNECT:
            self.conn = data[0]
            self.session += 1
            self.speech = SpeakerStream()
            self.hello_pending = False
            self.record_pending = False
            self.mtu = 23
            self.rx_line = bytearray()
            print("iPhone 已连接")

        elif event == IRQ_DISCONNECT and data[0] == self.conn:
            self.conn = None
            self.rx_line = bytearray()
            self.ble.gatts_read(self.rx)
            self.speech = None
            self.hello_pending = False
            self.record_pending = False
            self.ble.gatts_read(self.speaker)
            self._advertise()

        elif event == IRQ_MTU_EXCHANGED and data[0] == self.conn:
            self.mtu = data[1]
            print("协商后的 MTU:", self.mtu)

        elif event == IRQ_WRITE:
            conn, handle = data
            if conn == self.conn and handle == self.rx:
                self._receive(self.ble.gatts_read(self.rx))
            elif conn == self.conn and handle == self.speaker:
                self.speech.incoming.extend(self.ble.gatts_read(handle))

    def _receive(self, chunk):
        # 先按字节拼，整行到齐后再解码。中文字符可以跨包。
        parts = chunk.split(b"\n")
        for index, part in enumerate(parts):
            if self.rx_line is not None:
                if len(self.rx_line) + len(part) <= self.rx_limit:
                    self.rx_line.extend(part)
                else:
                    print("RX 单条消息超过", self.rx_limit, "字节，跳过该行")
                    self.rx_line = None

            if index < len(parts) - 1:
                line = self.rx_line
                self.rx_line = bytearray()
                if line:
                    try:
                        message = json.loads(bytes(line).decode("utf-8"))
                    except ValueError:
                        print("RX 收到无效的 UTF-8 JSON")
                        continue
                    self._dispatch(message)

    def _dispatch(self, message):
        # 语音控制直接写进本连接的 SpeakerStream：主循环解析后续语音之前就能看到截断位置。
        kind = message.get("t") if isinstance(message, dict) else None
        speech = self.speech
        if kind == "hello":
            version = message.get("v")
            print("收到 BLE 握手，App 协议版本", version)
            if speech is not None:
                speech.version = version if isinstance(version, int) else 1
            self.hello_pending = True
        elif kind == "record":
            self.record_pending = True
        elif kind == "speech_cancel":
            if speech is None:
                return
            clip_id = message.get("id")
            sent = message.get("sent")
            if isinstance(clip_id, int) and isinstance(sent, int):
                speech.cut(clip_id, sent)
            else:
                ids = message.get("ids")
                if isinstance(ids, list):
                    speech.cancel(i for i in ids if isinstance(i, int))
        else:
            self.on_navigation(message)

    def _notify(self, handle, data, session):
        conn = self.conn
        if conn is None or self.session != session:
            raise OSError("BLE 连接已断开或已更换")
        self.ble.gatts_notify(conn, handle, data)

    def _send(self, handle, payload, session, alignment=1):
        if session is None:
            session = self.session
        # MTU 默认 23，因此协商前每包最多 20 字节。
        size = min(MAX_NOTIFY, self.mtu - 3)
        size -= size % alignment
        view = memoryview(payload)

        for offset in range(0, len(view), size):
            chunk = view[offset:offset + size]
            for attempt in range(NOTIFY_RETRIES + 1):
                try:
                    self._notify(handle, chunk, session)
                    break
                except OSError as error:
                    if not error.args or error.args[0] != errno.ENOMEM or attempt == NOTIFY_RETRIES:
                        raise
                    # TX 和 AUDIO 保留原分包。重试时 _notify 会再次检查连接会话。
                    time.sleep_ms(NOTIFY_RETRY_MS)
            time.sleep_ms(CHUNK_DELAY_MS)

    def send_json(self, message, session=None):
        if session is None:
            session = self.session
        payload = json.dumps(message).encode("utf-8") + b"\n"
        if self.incomplete_tx_session == session:
            # 上次可能只发出了半行。先结束残行，接收端可单独解析本条消息。
            payload = b"\n" + payload
        try:
            self._send(self.tx, payload, session)
        except OSError:
            self.incomplete_tx_session = session
            raise
        self.incomplete_tx_session = None

    def send_pcm(self, pcm, session=None):
        # 每个 16 位样本占两个字节。PCM 原样发送，不加换行。
        if len(pcm) % 2:
            raise ValueError("PCM 缺少半个 16 位样本")
        self._send(self.audio, pcm, session, alignment=2)

    def send_video_chunk(self, frame, frame_id, offset, session):
        """一次通知包含小端 uint16 帧号、帧内偏移、总长度及 RGB565 字节。"""
        header = struct.pack("<HHH", frame_id, offset, len(frame))
        capacity = min(MAX_NOTIFY, self.mtu - 3) - len(header)
        count = min(capacity, len(frame) - offset)
        packet = bytearray(len(header) + count)
        packet[:len(header)] = header
        packet[len(header):] = frame[offset:offset + count]
        self._notify(self.video, packet, session)
        return count

"""NavAid BLE service for JSON, 16-bit PCM, and RGB565 image notifications."""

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
    # App messages include "t" and nav.route is a route ID; older cloud results omit "t" and use route for route details.
    if isinstance(message, dict) and "t" not in message and ("route" in message or "status" in message):
        try:
            print_navigation(message)
        except (AttributeError, KeyError, TypeError) as error:
            print("Invalid field in the received navigation JSON", error)
    else:
        print("Received BLE JSON", message)


class NavAidBLE:
    def __init__(self, *, rx_limit=RX_LIMIT):
        if rx_limit <= 0:
            raise ValueError("rx_limit must be greater than 0")

        import bluetooth

        self.on_navigation = _print_received
        self.rx_limit = rx_limit
        self.conn = None
        self.closing = False
        self.session = 0
        self.incomplete_tx_session = None
        self.mtu = 23
        self.rx_line = bytearray()
        self.speech = None
        self.hello_pending = False          # App sent hello; the main loop handles the reply.
        self.record_pending = False          # App sent record; the main loop treats it as a recording-button press.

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

            # Append consecutive writes; gatts_read() reads and clears this buffer.
            self.ble.gatts_set_buffer(self.rx, RX_BUFFER_BYTES, True)
            self.ble.gatts_set_buffer(self.speaker, 1024, True)

            # The primary advertising packet is 29 bytes; 0x07 marks a complete list of 128-bit service UUIDs.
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
        """Stop advertising, disconnect, and release BLE."""
        self.closing = True
        try:
            conn = self.conn
            if conn is not None:
                print("Disconnecting BLE")
                if self.ble.gap_disconnect(conn):
                    started = time.ticks_ms()
                    while self.conn == conn:
                        if time.ticks_diff(time.ticks_ms(), started) >= DISCONNECT_TIMEOUT_MS:
                            print("Timed out waiting for the BLE disconnect event")
                            break
                        time.sleep_ms(10)
        finally:
            self.ble.irq(None)
            self.conn = None
            self.rx_line = bytearray()
            self.speech = None
            print("Shutting down the BLE stack")
            self.ble.active(False)

    def _advertise(self):
        self.ble.gap_advertise(100_000, adv_data=self.adv)
        print("NavAid is advertising. Open the iPhone app")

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
            print("iPhone connected")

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
            print("Negotiated MTU:", self.mtu)

        elif event == IRQ_WRITE:
            conn, handle = data
            if conn == self.conn and handle == self.rx:
                self._receive(self.ble.gatts_read(self.rx))
            elif conn == self.conn and handle == self.speaker:
                self.speech.incoming.extend(self.ble.gatts_read(handle))

    def _receive(self, chunk):
        # Assemble bytes and decode only after a full line arrives; multibyte UTF-8 characters may span packets.
        parts = chunk.split(b"\n")
        for index, part in enumerate(parts):
            if self.rx_line is not None:
                if len(self.rx_line) + len(part) <= self.rx_limit:
                    self.rx_line.extend(part)
                else:
                    print("RX message is longer than", self.rx_limit, "bytes, skipping the line")
                    self.rx_line = None

            if index < len(parts) - 1:
                line = self.rx_line
                self.rx_line = bytearray()
                if line:
                    try:
                        message = json.loads(bytes(line).decode("utf-8"))
                    except ValueError:
                        print("RX received invalid UTF-8 JSON")
                        continue
                    self._dispatch(message)

    def _dispatch(self, message):
        # Write speech controls directly to this connection's SpeakerStream so the main loop sees the cutoff before parsing more audio.
        kind = message.get("t") if isinstance(message, dict) else None
        speech = self.speech
        if kind == "hello":
            version = message.get("v")
            print("Received the BLE hello, app protocol version", version)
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
            raise OSError("BLE connection was lost or replaced")
        self.ble.gatts_notify(conn, handle, data)

    def _send(self, handle, payload, session, alignment=1):
        if session is None:
            session = self.session
        # The default MTU is 23, allowing at most 20 payload bytes per packet before negotiation.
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
                    # Preserve existing TX and AUDIO packetization; _notify rechecks the connection session on retry.
                    time.sleep_ms(NOTIFY_RETRY_MS)
            time.sleep_ms(CHUNK_DELAY_MS)

    def send_json(self, message, session=None):
        if session is None:
            session = self.session
        payload = json.dumps(message).encode("utf-8") + b"\n"
        if self.incomplete_tx_session == session:
            # The previous write may have sent only a partial line; terminate it so the receiver can parse this message separately.
            payload = b"\n" + payload
        try:
            self._send(self.tx, payload, session)
        except OSError:
            self.incomplete_tx_session = session
            raise
        self.incomplete_tx_session = None

    def send_pcm(self, pcm, session=None):
        # Each 16-bit sample uses two bytes; send PCM as-is without a newline.
        if len(pcm) % 2:
            raise ValueError("PCM ends in the middle of a 16-bit sample")
        self._send(self.audio, pcm, session, alignment=2)

    def send_video_chunk(self, frame, frame_id, offset, session):
        """Each notification contains a little-endian uint16 frame ID, frame offset, total length, and RGB565 bytes."""
        header = struct.pack("<HHH", frame_id, offset, len(frame))
        capacity = min(MAX_NOTIFY, self.mtu - 3) - len(header)
        count = min(capacity, len(frame) - offset)
        packet = bytearray(len(header) + count)
        packet[:len(header)] = header
        packet[len(header):] = frame[offset:offset + count]
        self._notify(self.video, packet, session)
        return count

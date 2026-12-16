import struct

import nav_main
from drivers import speaker
from navaid.ble import RX_LIMIT, NavAidBLE
from navaid.speaker_stream import MAGIC, SpeakerStream

VISUAL_BIT = 1 << 14
EMERGENCY_SECONDS = 1.5


# Match app/Tests FakeTTS: repeat UTF-8 text plus a null byte, at 0.07 seconds per character, encoded as 8 kHz 16-bit audio.
def fake_tts(text, seconds=None, rate=8000):
    seconds = len(text) * 0.07 if seconds is None else seconds
    count = int(seconds * rate * 2)
    count -= count % 2
    pattern = text.encode() + b"\0"
    return (pattern * (count // len(pattern) + 1))[:count]


def text_of(pcm):
    return bytes(pcm[:400]).split(b"\0", 1)[0].decode("utf-8", "replace")


def clip_bytes(clip_id, text, seconds=None, rate=8000):
    pcm = fake_tts(text, seconds, rate)
    return struct.pack("<4sHHI", MAGIC, clip_id, rate, len(pcm)) + pcm


def write_wav(path, pcm, rate=16000, channels=1):
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + len(pcm), b"WAVE", b"fmt ", 16, 1, channels,
        rate, rate * channels * 2, channels * 2, 16, b"data", len(pcm),
    )
    path.write_bytes(header + pcm)


# MicroPython ticks_ms functions; tests advance the clock in milliseconds.
class Clock:
    def __init__(self):
        self.now = 0.0

    def ticks_ms(self):
        return int(self.now)

    def ticks_add(self, ticks, delta):
        return ticks + delta

    def ticks_diff(self, end, start):
        return end - start

    def sleep_ms(self, ms):
        self.now += ms


# Fake I2S output plays in real time at the sample rate. write blocks when the DMA buffer (ibuf) is full and advances the clock.
# deinit discards audio that has not yet played.
class Output:
    def __init__(self, clock, rate, channels, label, expected):
        self.clock = clock
        self.bytes_per_ms = rate * channels * 2 / 1000
        self.label = label
        self.expected = expected
        self.started = clock.now
        self.written = 0
        self.buffered = 0.0
        self.last = clock.now
        self.played = None

    def _drain(self):
        self.buffered = max(0.0, self.buffered - (self.clock.now - self.last) * self.bytes_per_ms)
        self.last = self.clock.now

    def write(self, block):
        assert self.played is None, "write after deinit"
        self._drain()
        overflow = self.buffered + len(block) - speaker.I2S_BUFFER_SIZE
        if overflow > 0:
            self.clock.now += overflow / self.bytes_per_ms
            self._drain()
        self.buffered += len(block)
        self.written += len(block)
        return len(block)

    def deinit(self):
        if self.played is None:
            self._drain()
            self.played = self.written - self.buffered

    def heard(self):
        if self.played is None:
            self._drain()
            played = self.written - self.buffered
        else:
            played = self.played
        return self.label if played >= self.expected else self.label + " (cut)"


# Speech-related ESP32-S3 components: NavAidBLE receives RX/SPEAKER, nav_main handles emergency alerts,
# RouteSpeaker playback, and _report_to_phone. Reuse firmware code while replacing BLE interrupts, I2S, and the clock.
class Board:
    def __init__(self, monkeypatch, tmp_path):
        self.clock = Clock()
        monkeypatch.setattr(speaker, "time", self.clock)
        monkeypatch.setattr(speaker, "_open_output", self._open_output)
        self.wav_pcm = fake_tts("EMERGENCY", EMERGENCY_SECONDS, rate=16000)
        self.wav_path = tmp_path / "emergency_warning.wav"
        write_wav(self.wav_path, self.wav_pcm)

        self.navigation = []
        self.sent = []
        self.outputs = []
        nav = self.nav = NavAidBLE.__new__(NavAidBLE)
        nav.on_navigation = self.navigation.append
        nav.rx_limit = RX_LIMIT
        nav.rx_line = bytearray()
        nav.conn = None
        nav.session = 0
        nav.speech = None
        nav.hello_pending = False
        nav.send_json = self._send_json

        self.speaker = speaker.RouteSpeaker()
        self.urgent = False
        self.latched = False
        self.emergency = None
        self.reported = False
        self.reported_session = None
        self._opening = None

    # Match IRQ_CONNECT, IRQ_DISCONNECT, and IRQ_WRITE handling in NavAidBLE._irq.
    def connect(self):
        nav = self.nav
        nav.conn = 1
        nav.session += 1
        nav.speech = SpeakerStream()
        nav.hello_pending = False
        nav.rx_line = bytearray()

    def disconnect(self):
        nav = self.nav
        nav.conn = None
        nav.rx_line = bytearray()
        nav.speech = None
        nav.hello_pending = False

    def receive(self, data):
        self.nav._receive(data)

    def speaker_write(self, data):
        if self.nav.speech is not None:
            self.nav.speech.incoming.extend(data)

    # Speech-related portion of one nav_main.main() loop iteration.
    def loop(self):
        urgent = self.urgent
        if urgent and not self.latched and self.emergency is None:
            self.speaker.interrupt()
            self.emergency = speaker.wav_playback(str(self.wav_path))
        self.latched = urgent
        if self.emergency is not None:
            self._opening = "EMERGENCY"
            try:
                next(self.emergency)
            except StopIteration:
                self.emergency = None
            finally:
                self._opening = None
        busy = urgent or self.emergency is not None
        self.speaker.poll(self.nav.speech, busy)
        if self.nav.session != self.reported_session:
            self.reported_session = self.nav.session
            self.reported = False
        self.reported = nav_main._report_to_phone(self.nav, self.speaker, busy, self.reported)
        self.clock.sleep_ms(nav_main.CHUNK_DELAY_MS)

    def run_until(self, ms):
        while self.clock.now < ms:
            self.loop()

    def run(self, ms):
        self.run_until(self.clock.now + ms)

    @property
    def heard(self):
        return [output.heard() for output in self.outputs]

    def events(self, kind):
        return [message for _, message in self.sent if message.get("t") == kind]

    def timeline(self):
        return "\n".join("  {:8.2f} s  {}".format(output.started / 1000, output.heard()) for output in self.outputs)

    def _send_json(self, message, session=None):
        self.sent.append((self.clock.now, message))

    def _open_output(self, rate, channels):
        if self._opening == "EMERGENCY":
            label, expected = "EMERGENCY", len(self.wav_pcm)
        else:
            pcm = self.speaker.queue[0][2]
            label, expected = text_of(pcm), len(pcm)
        output = Output(self.clock, rate, channels, label, expected)
        self.outputs.append(output)
        return output

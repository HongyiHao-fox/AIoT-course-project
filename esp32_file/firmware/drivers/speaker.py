import os
import struct
import sys
import time
from machine import I2S, Pin


WAV_PATH = "/recording.wav"
I2S_ID = 1
BCLK_PIN = 42
WS_PIN = 41
DOUT_PIN = 47
I2S_BUFFER_SIZE = 4096
READ_SIZE = 2048

# In this CAMERA firmware version, reopening I2S1 changes TX byte and bit order.
_LEGACY_S3_CAMERA = (sys.platform == "esp32" and os.uname().machine == "CAMERA with ESP32S3"
                     and os.uname().release == "1.21.0")
_S3_I2S1_TX_CONF = 0x6002D024
_TX_BIG_ENDIAN = 1 << 7
_TX_UPDATE = 1 << 8
_TX_LSB_FIRST = 1 << 18


def _set_s3_pcm_order():
    from machine import mem32

    conf = mem32[_S3_I2S1_TX_CONF]
    wrong_order = _TX_BIG_ENDIAN | _TX_LSB_FIRST
    if conf & wrong_order:
        # PCM is little-endian in memory, while I2S transmits the most significant bit first; wait for TX clock-domain confirmation after updating.
        mem32[_S3_I2S1_TX_CONF] = (conf & ~wrong_order) | _TX_UPDATE
        started = time.ticks_ms()
        while mem32[_S3_I2S1_TX_CONF] & _TX_UPDATE:
            if time.ticks_diff(time.ticks_ms(), started) >= 20:
                raise OSError("I2S1 TX format update timed out")


def _open_output(rate, channels):
    output = I2S(
        I2S_ID, sck=Pin(BCLK_PIN), ws=Pin(WS_PIN), sd=Pin(DOUT_PIN),
        mode=I2S.TX, bits=16, format=I2S.MONO if channels == 1 else I2S.STEREO,
        rate=rate, ibuf=I2S_BUFFER_SIZE,
    )
    if _LEGACY_S3_CAMERA and I2S_ID == 1:
        try:
            _set_s3_pcm_order()
        except BaseException:
            output.deinit()
            raise
    return output


def _drain_ms(rate, channels):
    return 1000 * I2S_BUFFER_SIZE // (rate * channels * 2) + 200


VISUAL = 1  # High 2 bits of clip ID: 0 route, 1 visual alert (for apps that replied with hello v2).
VISUAL_MAX_WAIT_MS = 2500  # Drop a visual alert if playback has not started within this interval.
MAX_EVENTS = 16


class RouteSpeaker:
    """Write at most 20 ms of PCM per main-loop iteration; continue handling BLE and buttons while DMA drains.

    Route speech moves ahead of visual alerts that have not started. Emergency alerts or recording discard visual alerts,
    while route speech is retained and replayed from the beginning; clips cancelled by the phone are not played."""

    def __init__(self):
        self.stream = None
        self.queue = []  # [clip ID, sample rate, PCM, category, received time]
        self.output = None
        self.offset = 0
        self.drain_until = None
        self.playing = None  # Clip ID at the queue head that has started playing.
        self.events = []  # Events to report to the phone: (clip ID, "play" | "done" | "drop").

    def pause(self):
        # The current clip remains at the queue head and will replay from its beginning.
        if self.output is not None:
            self.output.deinit()
            self.output = None
        self.offset = 0
        self.drain_until = None
        self.playing = None

    def interrupt(self):
        """Stop output for an emergency alert or recording; discard visual alerts and replay route speech from the beginning."""
        self.pause()
        kept = []
        for clip in self.queue:
            if clip[3] == VISUAL:
                print("Dropped visual alert #{} (interrupted)".format(clip[0]))
                self._event(clip[0], "drop")
            else:
                kept.append(clip)
        self.queue = kept

    def close(self):
        self.pause()
        self.queue = []
        self.stream = None
        self.events = []

    def poll(self, stream, recording):
        if self.stream is not stream:
            self.close()
            self.stream = stream
        if stream is None:
            return False
        if stream.incoming or stream.cut_pending():
            for clip_id, rate, pcm in stream.drain():
                self._add(stream, clip_id, rate, pcm)
        if self.queue:
            self._discard(stream)
        if self.queue and not recording:
            clip = self.queue[0]
            try:
                self._play_step(clip)
            except (OSError, ValueError, MemoryError) as error:
                print("Failed to play speech #{}".format(clip[0]), error)
                self.pause()
                self.queue.pop(0)
                self._event(clip[0], "drop")
        return bool(self.queue or stream.busy())

    def _add(self, stream, clip_id, rate, pcm):
        if clip_id in stream.cancelled:
            print("Speech #{} cancelled by the phone".format(clip_id))
            self._event(clip_id, "drop")
            return
        kind = clip_id >> 14 if stream.version >= 2 else 0
        print("Received speech #{}, {} bytes, about {:.1f} s".format(clip_id, len(pcm), len(pcm) / (2 * rate)))
        clip = [clip_id, rate, pcm, kind, time.ticks_ms()]
        if kind != VISUAL:
            for index, queued in enumerate(self.queue):
                if queued[3] == VISUAL and not (index == 0 and self.playing is not None):
                    self.queue.insert(index, clip)
                    return
        self.queue.append(clip)

    def _stale(self, stream, clip, started, now):
        if clip[0] in stream.cancelled:
            return "cancelled by the phone"
        if clip[3] == VISUAL and not started and time.ticks_diff(now, clip[4]) > VISUAL_MAX_WAIT_MS:
            return "waited too long"
        return None

    def _discard(self, stream):
        now = time.ticks_ms()
        kept = None
        for index, clip in enumerate(self.queue):
            started = index == 0 and self.playing is not None
            reason = self._stale(stream, clip, started, now)
            if reason is None:
                if kept is not None:
                    kept.append(clip)
                continue
            if kept is None:
                kept = self.queue[:index]
            if started:
                self.pause()
            print("Dropped speech #{} ({})".format(clip[0], reason))
            self._event(clip[0], "drop")
        if kept is not None:
            self.queue = kept

    def _event(self, clip_id, state):
        if self.stream is not None and self.stream.version >= 2:
            self.events.append((clip_id, state))
            if len(self.events) > MAX_EVENTS:
                self.events = self.events[-MAX_EVENTS:]

    def _play_step(self, clip):
        clip_id, rate, pcm = clip[0], clip[1], clip[2]
        if self.drain_until is not None:
            if time.ticks_diff(time.ticks_ms(), self.drain_until) >= 0:
                self.pause()
                self.queue.pop(0)
                print("Finished speech #{}".format(clip_id))
                self._event(clip_id, "done")
            return
        if self.output is None:
            self.output = _open_output(rate, 1)
            self.playing = clip_id
            print("Playing speech #{}".format(clip_id))
            self._event(clip_id, "play")
        size = min(1024, (rate // 50) * 2)
        block = memoryview(pcm)[self.offset:self.offset + size]
        written = self.output.write(block)
        if not written or written % 2 or written > len(block):
            raise OSError("I2S write failed")
        self.offset += written
        if self.offset == len(pcm):
            self.drain_until = time.ticks_add(time.ticks_ms(), _drain_ms(rate, 1))


def read_wav_format(wav):
    header = wav.read(12)
    if len(header) != 12 or header[:4] != b"RIFF" or header[8:] != b"WAVE":
        raise ValueError("Expected a RIFF WAV file")

    audio_format = None
    while True:
        header = wav.read(8)
        if len(header) != 8:
            raise ValueError("WAV data chunk is missing")
        chunk_id, chunk_size = struct.unpack("<4sI", header)
        next_chunk = wav.tell() + chunk_size + (chunk_size & 1)

        if chunk_id == b"fmt ":
            fmt = wav.read(min(chunk_size, 16))
            if len(fmt) != 16:
                raise ValueError("Incomplete WAV format chunk")
            encoding, channels, rate, _, frame_bytes, bits = struct.unpack("<HHIIHH", fmt)
            if encoding != 1 or bits != 16 or channels not in (1, 2):
                raise ValueError("Use a 16-bit PCM WAV file with 1 or 2 channels")
            if not 8000 <= rate <= 96000 or frame_bytes != channels * 2:
                raise ValueError("Invalid WAV frame size or sample rate outside 8-96 kHz")
            audio_format = (channels, rate, frame_bytes)
        elif chunk_id == b"data":
            if audio_format is None:
                raise ValueError("WAV format chunk must precede audio data")
            channels, rate, frame_bytes = audio_format
            if chunk_size == 0 or chunk_size % frame_bytes:
                raise ValueError("WAV data must contain complete audio frames")
            return channels, rate, chunk_size

        wav.seek(next_chunk)


def wav_playback(path):
    """Play a local WAV in chunks, yielding so the main loop can handle sensors and BLE."""
    with open(path, "rb") as wav:
        channels, rate, remaining = read_wav_format(wav)
        print("Playing", path, "at", rate, "Hz,", channels, "channel(s)")

        speaker = _open_output(rate, channels)
        try:
            buffer = memoryview(bytearray(READ_SIZE))
            while remaining:
                block = buffer[:min(len(buffer), remaining)]
                if wav.readinto(block) != len(block):
                    raise OSError("WAV file ended before all audio data was read")
                if speaker.write(block) != len(block):
                    raise OSError("I2S write was incomplete")
                remaining -= len(block)
                if remaining:
                    yield 0

            deadline = time.ticks_add(time.ticks_ms(), _drain_ms(rate, channels))
            delay = time.ticks_diff(deadline, time.ticks_ms())
            while delay > 0:
                yield delay
                delay = time.ticks_diff(deadline, time.ticks_ms())
        finally:
            speaker.deinit()

    print("Playback complete")


def play_wav(path=WAV_PATH):
    for delay in wav_playback(path):
        if delay:
            time.sleep_ms(delay)


if __name__ == "__main__":
    play_wav()

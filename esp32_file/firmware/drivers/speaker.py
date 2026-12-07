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

# 这版 CAMERA 固件重新打开 I2S1 时，TX 的字节序和位序会变化。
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
        # 内存里是小端 PCM，I2S 线上先发最高位。更新后等待 TX 时钟域确认。
        mem32[_S3_I2S1_TX_CONF] = (conf & ~wrong_order) | _TX_UPDATE
        started = time.ticks_ms()
        while mem32[_S3_I2S1_TX_CONF] & _TX_UPDATE:
            if time.ticks_diff(time.ticks_ms(), started) >= 20:
                raise OSError("I2S1 TX 格式更新超时")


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


VISUAL = 1  # 片段号高 2 位的类别：0 路线，1 视觉提醒（只有回过 hello v2 的 App 才这样编号）
VISUAL_MAX_WAIT_MS = 2500  # 视觉提醒收到后这么久还没开始播就丢掉，不补播过时的画面
MAX_EVENTS = 16


class RouteSpeaker:
    """主循环每轮送至多 20 ms PCM；等待 DMA 排空时继续处理 BLE 和按键。

    路线语音插到还没开始播的视觉提醒前面。紧急告警或录音打断时，视觉提醒丢掉，
    路线语音留着、之后从句首重播；手机取消的片段不播。"""

    def __init__(self):
        self.stream = None
        self.queue = []  # [片段号, 采样率, pcm, 类别, 收到的时间]
        self.output = None
        self.offset = 0
        self.drain_until = None
        self.playing = None  # 已经开始输出的队首片段号
        self.events = []  # 要告诉手机的 (片段号, "play" | "done" | "drop")

    def pause(self):
        # 当前片段仍在队首，之后从句首重播。
        if self.output is not None:
            self.output.deinit()
            self.output = None
        self.offset = 0
        self.drain_until = None
        self.playing = None

    def interrupt(self):
        """紧急告警或录音：停止输出，丢掉视觉提醒，路线语音之后从句首重播。"""
        self.pause()
        kept = []
        for clip in self.queue:
            if clip[3] == VISUAL:
                print("丢弃视觉提醒 #{}（被打断）".format(clip[0]))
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
                print("播放语音 #{} 失败".format(clip[0]), error)
                self.pause()
                self.queue.pop(0)
                self._event(clip[0], "drop")
        return bool(self.queue or stream.busy())

    def _add(self, stream, clip_id, rate, pcm):
        if clip_id in stream.cancelled:
            print("语音 #{} 已被手机取消".format(clip_id))
            self._event(clip_id, "drop")
            return
        kind = clip_id >> 14 if stream.version >= 2 else 0
        print("收到语音 #{}，{} 字节，约 {:.1f} 秒".format(clip_id, len(pcm), len(pcm) / (2 * rate)))
        clip = [clip_id, rate, pcm, kind, time.ticks_ms()]
        if kind != VISUAL:
            for index, queued in enumerate(self.queue):
                if queued[3] == VISUAL and not (index == 0 and self.playing is not None):
                    self.queue.insert(index, clip)
                    return
        self.queue.append(clip)

    def _stale(self, stream, clip, started, now):
        if clip[0] in stream.cancelled:
            return "手机取消"
        if clip[3] == VISUAL and not started and time.ticks_diff(now, clip[4]) > VISUAL_MAX_WAIT_MS:
            return "等太久"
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
            print("丢弃语音 #{}（{}）".format(clip[0], reason))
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
                print("播放完成 #{}".format(clip_id))
                self._event(clip_id, "done")
            return
        if self.output is None:
            self.output = _open_output(rate, 1)
            self.playing = clip_id
            print("开始播放 #{}".format(clip_id))
            self._event(clip_id, "play")
        size = min(1024, (rate // 50) * 2)
        block = memoryview(pcm)[self.offset:self.offset + size]
        written = self.output.write(block)
        if not written or written % 2 or written > len(block):
            raise OSError("I2S 写入失败")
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
    """逐块播放本地 WAV。每次 yield 后主循环可以继续处理传感器和 BLE。"""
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

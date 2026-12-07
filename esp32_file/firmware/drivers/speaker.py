import struct
import time
from machine import I2S, Pin


WAV_PATH = "/recording.wav"
I2S_ID = 1
BCLK_PIN = 42
WS_PIN = 41
DOUT_PIN = 47
I2S_BUFFER_SIZE = 4096
READ_SIZE = 2048


def _open_output(rate, channels):
    return I2S(
        I2S_ID, sck=Pin(BCLK_PIN), ws=Pin(WS_PIN), sd=Pin(DOUT_PIN),
        mode=I2S.TX, bits=16, format=I2S.MONO if channels == 1 else I2S.STEREO,
        rate=rate, ibuf=I2S_BUFFER_SIZE,
    )


def _drain_ms(rate, channels):
    return 1000 * I2S_BUFFER_SIZE // (rate * channels * 2) + 200


class RouteSpeaker:
    """主循环每轮送至多 20 ms PCM；等待 DMA 排空时继续处理 BLE 和按键。"""

    def __init__(self):
        self.stream = None
        self.queue = []
        self.output = None
        self.offset = 0
        self.drain_until = None

    def pause(self):
        # 当前片段仍在队首，录音结束后从句首重播。
        if self.output is not None:
            self.output.deinit()
            self.output = None
        self.offset = 0
        self.drain_until = None

    def close(self):
        self.pause()
        self.queue = []
        self.stream = None

    def poll(self, stream, recording):
        if self.stream is not stream:
            self.close()
            self.stream = stream
        if stream is None:
            return False
        if stream.incoming:
            for clip in stream.drain():
                clip_id, rate, pcm = clip
                print("收到语音 #{}，{} 字节，约 {:.1f} 秒".format(
                    clip_id, len(pcm), len(pcm) / (2 * rate)))
                self.queue.append(clip)
        if self.queue and not recording:
            clip_id, rate, pcm = self.queue[0]
            try:
                self._play_step(clip_id, rate, pcm)
            except (OSError, ValueError, MemoryError) as error:
                print("播放语音 #{} 失败".format(clip_id), error)
                self.pause()
                self.queue.pop(0)
        return bool(self.queue or stream.busy())

    def _play_step(self, clip_id, rate, pcm):
        if self.drain_until is not None:
            if time.ticks_diff(time.ticks_ms(), self.drain_until) >= 0:
                self.pause()
                self.queue.pop(0)
                print("播放完成 #{}".format(clip_id))
            return
        if self.output is None:
            self.output = _open_output(rate, 1)
            print("开始播放 #{}".format(clip_id))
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

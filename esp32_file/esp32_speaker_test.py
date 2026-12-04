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


def play_wav(path=WAV_PATH):
    with open(path, "rb") as wav:
        channels, rate, remaining = read_wav_format(wav)
        print("Playing", path, "at", rate, "Hz,", channels, "channel(s)")

        speaker = I2S(
            I2S_ID, sck=Pin(BCLK_PIN), ws=Pin(WS_PIN), sd=Pin(DOUT_PIN),
            mode=I2S.TX, bits=16, format=I2S.MONO if channels == 1 else I2S.STEREO,
            rate=rate, ibuf=I2S_BUFFER_SIZE,
        )
        try:
            buffer = memoryview(bytearray(READ_SIZE))
            while remaining:
                block = buffer[:min(len(buffer), remaining)]
                if wav.readinto(block) != len(block):
                    raise OSError("WAV file ended before all audio data was read")
                if speaker.write(block) != len(block):
                    raise OSError("I2S write was incomplete")
                remaining -= len(block)

            # Allow time for the I2S buffer and DMA to transmit the last samples.
            time.sleep_ms(1000 * I2S_BUFFER_SIZE // (rate * channels * 2) + 200)
        finally:
            speaker.deinit()

    print("Playback complete")


if __name__ == "__main__":
    play_wav()

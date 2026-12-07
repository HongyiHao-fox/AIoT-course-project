"""增量解析 NavAid 路线语音。每个 BLE 连接使用独立的接收缓冲和解析状态。"""

import struct

MAGIC = b"NVSP"
HEADER_SIZE = 12
MAX_PCM_BYTES = 192000


class SpeakerStream:
    def __init__(self):
        self.incoming = bytearray()
        self.header = bytearray()
        self.remaining = 0
        self.pcm = None

    def busy(self):
        return bool(self.incoming or self.header or self.remaining)

    def drain(self):
        # IRQ 总是追加到当前缓冲。交换后，新写入不会改变正在解析的字节。
        chunk = self.incoming
        self.incoming = bytearray()
        return self.feed(chunk)

    def feed(self, chunk):
        """按到达顺序返回本批收齐的 (id, rate, pcm)，保留未收完的片段。"""
        clips = []
        data = memoryview(chunk)
        pos = 0
        while pos < len(data):
            if self.remaining:
                count = min(self.remaining, len(data) - pos)
                if self.pcm is not None:
                    offset = len(self.pcm) - self.remaining
                    self.pcm[offset:offset + count] = data[pos:pos + count]
                self.remaining -= count
                pos += count
                if not self.remaining and self.pcm is not None:
                    clips.append((self.clip_id, self.rate, self.pcm))
                    self.pcm = None
                continue

            if len(self.header) < len(MAGIC):
                value = data[pos]
                pos += 1
                if value == MAGIC[len(self.header)]:
                    self.header.append(value)
                else:
                    self.header = bytearray(b"N" if value == MAGIC[0] else b"")
                continue

            count = min(HEADER_SIZE - len(self.header), len(data) - pos)
            self.header.extend(data[pos:pos + count])
            pos += count
            if len(self.header) < HEADER_SIZE:
                continue
            _, self.clip_id, self.rate, size = struct.unpack("<4sHHI", self.header)
            self.header = bytearray()
            if not (8000 <= self.rate <= 48000 and 0 < size <= MAX_PCM_BYTES and size % 2 == 0):
                continue
            self.remaining = size
            try:
                self.pcm = bytearray(size)
            except MemoryError:
                # 按已知长度跳过载荷，避免将 PCM 中偶然出现的 NVSP 误读为片头。
                print("内存不足，丢弃语音 #{}（{} 字节）".format(self.clip_id, size))
        return clips


def verify_parser():
    """在 CPython 或板端测试分包、无效片头、连续片段和载荷中的魔数。"""
    first = bytes(range(200)) * 3
    second = b"NVSP" * 67
    bad_headers = b"".join(struct.pack("<4sHHI", MAGIC, 0, rate, size)
                           for rate, size in ((8000, 0), (8000, 3), (8000, 192002),
                                              (7999, 4), (48001, 4)))
    stream = (b"noiseNVN" + bad_headers
              + struct.pack("<4sHHI", MAGIC, 7, 8000, len(first)) + first
              + struct.pack("<4sHHI", MAGIC, 8, 48000, len(second)) + second)
    for step in (1, 20, 182, 244, len(stream)):
        parser = SpeakerStream()
        clips = []
        for offset in range(0, len(stream), step):
            clips.extend(parser.feed(stream[offset:offset + step]))
        assert clips == [(7, 8000, first), (8, 48000, second)]
        assert not parser.busy()
    print("SPEAKER 流解析测试通过")

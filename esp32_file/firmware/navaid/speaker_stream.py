"""Incrementally parse NavAid route speech with a separate receive buffer and parser state per BLE connection."""

import struct

MAGIC = b"NVSP"
HEADER_SIZE = 12
MAX_PCM_BYTES = 192000
MAX_CUTS = 8
MAX_CANCELLED = 16


class SpeakerStream:
    def __init__(self):
        self.incoming = bytearray()
        self.header = bytearray()
        self.remaining = 0
        self.pcm = None
        self.clip_id = None
        self.rate = 0
        self.taken = 0          # Number of bytes parsed from the current clip, including its header.
        # These values are written by RX messages (hello, speech_cancel) in the BLE interrupt and read by the main loop.
        self.version = 1
        self.cuts = {}
        self.cancelled = []

    def busy(self):
        return bool(self.incoming or self.header or self.remaining)

    def cut(self, clip_id, sent):
        """The phone stopped an in-flight sentence; sent bytes include its header, and subsequent bytes belong to the next sentence."""
        if len(self.cuts) >= MAX_CUTS:
            self.cuts = {}
        self.cuts[clip_id] = sent

    def cancel(self, clip_ids):
        """Cancel fully sent sentences (for example, after a route change); the player checks this list before queueing and playback."""
        self.cancelled = (self.cancelled + list(clip_ids))[-MAX_CANCELLED:]

    def cut_pending(self):
        return bool(self.remaining) and self.clip_id in self.cuts

    def drain(self):
        # The IRQ only appends to the active buffer; swapping buffers keeps new writes from changing bytes being parsed.
        chunk = self.incoming
        self.incoming = bytearray()
        return self.feed(chunk)

    def feed(self, chunk):
        """Return complete (id, rate, pcm) clips in arrival order and retain incomplete clips."""
        clips = []
        data = memoryview(chunk)
        pos = 0
        while True:
            if self.remaining:
                limit = self.cuts.get(self.clip_id)
                if limit is not None and self.taken >= limit:
                    print("Phone stopped sending speech #{}, dropped the {} bytes received".format(self.clip_id, self.taken))
                    self._end_clip()
                    continue
            if pos >= len(data):
                break

            if self.remaining:
                count = min(self.remaining, len(data) - pos)
                limit = self.cuts.get(self.clip_id)
                if limit is not None:
                    count = min(count, limit - self.taken)
                if self.pcm is not None:
                    offset = len(self.pcm) - self.remaining
                    self.pcm[offset:offset + count] = data[pos:pos + count]
                self.remaining -= count
                self.taken += count
                pos += count
                if not self.remaining:
                    if self.pcm is not None:
                        clips.append((self.clip_id, self.rate, self.pcm))
                    self._end_clip()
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
            self.taken = HEADER_SIZE
            try:
                self.pcm = bytearray(size)
            except MemoryError:
                # Skip payloads by their known length so NVSP bytes inside PCM are not mistaken for a header.
                print("Out of memory, dropped speech #{} ({} bytes)".format(self.clip_id, size))
        return clips

    def _end_clip(self):
        self.cuts.pop(self.clip_id, None)
        self.pcm = None
        self.remaining = 0
        self.taken = 0


def verify_parser():
    """Test packet splitting, invalid headers, consecutive clips, magic bytes in payloads, and mid-transfer stops on CPython or board."""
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

    # Clip 9 is stopped after its header and 188 PCM bytes; clip 10 follows immediately.
    cut_clip = struct.pack("<4sHHI", MAGIC, 9, 8000, 4000) + b"NVSP" * 1000
    sent = 200
    stream = cut_clip[:sent] + struct.pack("<4sHHI", MAGIC, 10, 8000, len(first)) + first
    for step in (20, 182, len(stream)):
        parser = SpeakerStream()
        parser.cut(9, sent)
        clips = []
        for offset in range(0, len(stream), step):
            clips.extend(parser.feed(stream[offset:offset + step]))
        assert clips == [(10, 8000, first)]
        assert not parser.busy() and not parser.cuts
    print("SPEAKER stream parser test passed")

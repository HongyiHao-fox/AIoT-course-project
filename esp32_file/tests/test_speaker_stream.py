from fakes import clip_bytes, fake_tts
from navaid.speaker_stream import HEADER_SIZE, MAX_CANCELLED, MAX_CUTS, SpeakerStream, verify_parser


def test_board_self_test():
    verify_parser()


def test_cut_after_all_sent_bytes_arrived():
    # Bytes already sent arrive before the cutoff marker; when it arrives, end this clip immediately and parse the next normally.
    cut = clip_bytes(9, "Bicycle ahead.")
    stream = SpeakerStream()
    stream.incoming.extend(cut[:300])
    assert stream.drain() == []
    assert stream.busy() and not stream.cut_pending()
    stream.cut(9, 300)
    assert stream.cut_pending()
    assert stream.drain() == []
    assert not stream.busy() and not stream.cuts

    stream.incoming.extend(clip_bytes(10, "Turn left."))
    assert stream.drain() == [(10, 8000, fake_tts("Turn left."))]


def test_cut_inside_one_write_with_next_clip():
    # One write contains both the truncated clip's tail and the next clip.
    first = clip_bytes(16389, "Car ahead.")
    second = clip_bytes(6, "Turn right.")
    stream = SpeakerStream()
    stream.cut(16389, 5642)
    stream.incoming.extend(first[:5642] + second)
    assert stream.drain() == [(6, 8000, fake_tts("Turn right."))]


def test_cut_of_a_clip_that_finished_is_harmless():
    stream = SpeakerStream()
    stream.incoming.extend(clip_bytes(3, "Turn left."))
    assert len(stream.drain()) == 1
    stream.cut(3, HEADER_SIZE + 10)
    assert not stream.cut_pending()
    stream.incoming.extend(clip_bytes(4, "Turn right."))
    assert [clip[0] for clip in stream.drain()] == [4]


def test_bounded_lists():
    stream = SpeakerStream()
    for clip_id in range(MAX_CUTS * 3):
        stream.cut(clip_id, 100)
    assert len(stream.cuts) <= MAX_CUTS
    stream.cancel(range(40))
    assert stream.cancelled == list(range(40 - MAX_CANCELLED, 40))

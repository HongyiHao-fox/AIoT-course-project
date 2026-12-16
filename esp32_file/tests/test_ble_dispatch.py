import struct
import wave

import machine
import pytest

import nav_main
from drivers.speaker import RouteSpeaker
from navaid.ble import RX_LIMIT, NavAidBLE, _print_received
from navaid.speaker_stream import SpeakerStream


@pytest.fixture
def nav():
    nav = NavAidBLE.__new__(NavAidBLE)
    nav.navigation = []
    nav.on_navigation = nav.navigation.append
    nav.rx_limit = RX_LIMIT
    nav.rx_line = bytearray()
    nav.speech = SpeakerStream()
    nav.hello_pending = False
    nav.record_pending = False
    nav.conn = 1
    nav.session = 1
    nav.sent = []
    nav.send_json = lambda message, session=None: nav.sent.append(message)
    return nav


def test_hello_sets_protocol_version(nav):
    nav._receive(b'{"t":"hello","v":2}\n')
    assert nav.speech.version == 2 and nav.hello_pending


def test_hello_with_unknown_version_falls_back_to_1(nav):
    nav._receive(b'{"t":"hello","v":"2"}\n')
    assert nav.speech.version == 1 and nav.hello_pending


def test_speech_cancel_forms(nav):
    nav._receive(b'{"t":"speech_cancel","id":16389,"sent":5642}\n')
    assert nav.speech.cuts == {16389: 5642}
    nav._receive(b'{"t":"speech_cancel","ids":[2,"x",3]}\n')
    assert nav.speech.cancelled == [2, 3]
    nav._receive(b'{"t":"speech_cancel","id":"7","sent":100}\n')
    assert nav.speech.cuts == {16389: 5642}
    assert nav.navigation == []


def test_lines_split_across_writes_and_other_messages_go_to_navigation(nav):
    data = b'{"t":"speech_cancel","ids":[7]}\n{"t":"nav","status":"ok","now":"Turn left onto Broadway"}\n'
    for offset in range(0, len(data), 5):
        nav._receive(data[offset:offset + 5])
    assert nav.speech.cancelled == [7]
    assert nav.navigation == [{"t": "nav", "status": "ok", "now": "Turn left onto Broadway"}]


def test_serial_log_shows_app_route_number_and_legacy_route_details(nav, capsys):
    nav.on_navigation = _print_received
    nav._receive(b'{"t":"dest","name":"Library","status":"ok"}\n')
    nav._receive(b'{"t":"nav","status":"ok","route":1,"now":"Turn ')
    nav._receive(b'left"}\n')
    nav._receive(b'{"status":"ok","route":{"distance_m":120,"steps":[]}}\n')
    output = capsys.readouterr().out
    assert "Library" in output and "Turn left" in output
    assert "Total walking distance 120 m" in output
    assert "Invalid field" not in output


def test_app_nav_message_is_not_printed_as_an_old_cloud_result(capsys):
    _print_received({"t": "nav", "status": "ok", "trip": "L1", "route": 1, "step": 0, "now": "Head south"})
    assert "Invalid field" not in capsys.readouterr().out
    _print_received({"status": "ok", "route": {"distance_m": 120, "steps": []}})
    assert "Total walking distance 120 m" in capsys.readouterr().out


def test_speech_commands_without_a_connection_are_ignored(nav):
    nav.speech = None
    nav._receive(b'{"t":"speech_cancel","ids":[1]}\n{"t":"speech_cancel","id":1,"sent":20}\n')
    assert nav.navigation == []


def test_report_answers_hello_and_stays_quiet_for_version_1(nav):
    speaker = RouteSpeaker()
    speaker.events = [(1, "play")]
    nav._receive(b'{"t":"hello","v":1}\n')
    assert nav_main._report_to_phone(nav, speaker, True, False) is False
    assert nav.sent == [{"t": "hello", "v": 2}]
    assert not nav.hello_pending


def test_report_emergency_changes_and_one_event_per_loop(nav):
    speaker = RouteSpeaker()
    speaker.events = [(5, "play"), (5, "done")]
    nav._receive(b'{"t":"hello","v":2}\n')
    reported = nav_main._report_to_phone(nav, speaker, True, False)
    assert nav.sent == [{"t": "hello", "v": 2}, {"t": "emergency", "on": True}, {"t": "speech", "id": 5, "state": "play"}]
    reported = nav_main._report_to_phone(nav, speaker, True, reported)
    reported = nav_main._report_to_phone(nav, speaker, False, reported)
    assert nav.sent[3:] == [{"t": "speech", "id": 5, "state": "done"}, {"t": "emergency", "on": False}]
    assert reported is False


def test_report_retries_hello_after_a_send_error(nav):
    def broken(message, session=None):
        raise OSError("BLE connection was lost or replaced")

    nav.send_json = broken
    nav._receive(b'{"t":"hello","v":2}\n')
    nav_main._report_to_phone(nav, RouteSpeaker(), False, False)
    assert nav.hello_pending


@pytest.mark.parametrize("source", ["app", "button"])
def test_record_and_upload_left_pcm_after_warmup(nav, tmp_path, monkeypatch, source):
    if source == "app":
        nav._receive(b'{"t":"record"}\n')
    assert nav_main._want_recording(nav, source == "button", False, False) == source
    assert nav.sent == []
    assert not nav_main._want_recording(nav, False, False, False)

    class Mic:
        RX, STEREO = 1, 2

        def __init__(self, *args, **kwargs):
            self.frames = 0

        def readinto(self, buf):
            if self.frames < nav_main.RATE // 2:
                assert not nav.sent
                buf[:] = bytes(len(buf))
            else:
                assert bool(nav.sent) == (source == "app")
                frames = b"".join(struct.pack("<ii", left << 16, 0)
                                  for left in (1000, -1500, 25000, -30000))
                buf[:] = frames * (len(buf) // len(frames))
            self.frames += len(buf) // 8
            return len(buf)

        def deinit(self):
            pass

    monkeypatch.setattr(machine, "I2S", Mic)
    path = tmp_path / "recording.wav"
    monkeypatch.setattr(nav_main, "WAV_PATH", str(path))
    received = bytearray()

    def receive_pcm(chunk, session):
        assert session == nav.session and nav.sent[-1]["t"] == "audio_start"
        received.extend(chunk)

    nav.send_pcm = receive_pcm
    nav_main._record_and_send(nav, 17, nav.session, source, lambda: False, lambda: False)
    expected = struct.pack("<hhhh", 2000, -3000, 32767, -32768) * 20000
    with wave.open(str(path), "rb") as wav:
        assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) == (1, 2, 16000, 80000)
        assert wav.readframes(80000) == received == expected
    replies = [{"t": "record", "state": "start", "seconds": 5}] if source == "app" else []
    assert nav.sent == replies + [
        {"t": "audio_start", "id": 17, "rate": 16000, "bits": 16, "ch": 1, "bytes": len(expected)},
        {"t": "audio_end", "id": 17},
    ]


def test_record_request_during_emergency_is_answered_busy(nav):
    nav._receive(b'{"t":"record"}\n')
    assert not nav_main._want_recording(nav, False, False, True)
    assert nav.sent == [{"t": "record", "state": "busy"}]
    assert not nav.record_pending


def test_record_request_while_recording_is_dropped_without_a_reply(nav):
    nav._receive(b'{"t":"record"}\n')
    assert not nav_main._want_recording(nav, False, True, False)
    assert nav.sent == [] and not nav.record_pending


def test_button_press_still_records_and_sends_no_reply(nav):
    assert nav_main._want_recording(nav, True, False, False)
    assert not nav_main._want_recording(nav, True, False, True)
    assert not nav_main._want_recording(nav, True, True, False)
    assert nav.sent == []


def test_record_without_a_connection_does_not_start(nav, capsys):
    nav.conn = None
    assert not nav_main._want_recording(nav, True, False, False)
    assert "Connect the phone" in capsys.readouterr().out


def test_record_reply_that_cannot_be_sent_does_not_upload(nav, monkeypatch):
    def broken(message, session=None):
        raise OSError("BLE connection was lost or replaced")

    nav.send_json = broken
    nav._receive(b'{"t":"record"}\n')
    source = nav_main._want_recording(nav, False, False, False)

    def ready(path, *, on_ready, **kwargs):
        on_ready()
        pytest.fail("Recording must not continue after the connection is lost")

    monkeypatch.setattr(nav_main, "record_wav", ready)
    with pytest.raises(OSError):
        nav_main._record_and_send(nav, 1, nav.session, source, lambda: False, lambda: False)

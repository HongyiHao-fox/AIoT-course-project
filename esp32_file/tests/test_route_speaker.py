from fakes import VISUAL_BIT, clip_bytes

HELLO = b'{"t":"hello","v":2}\n'


def speech_events(board):
    return [(message["id"], message["state"]) for message in board.events("speech")]


def test_play_and_done_are_reported(board):
    board.connect()
    board.receive(HELLO)
    board.speaker_write(clip_bytes(7, "Turn left."))
    board.run(3000)
    assert board.heard == ["Turn left."]
    assert board.events("hello") == [{"t": "hello", "v": 2}]
    assert speech_events(board) == [(7, "play"), (7, "done")]


def test_route_clip_goes_ahead_of_visual_clips_that_have_not_started(board):
    board.connect()
    board.receive(HELLO)
    board.speaker_write(clip_bytes(VISUAL_BIT | 1, "Bicycle ahead.", seconds=0.5))
    board.run(50)
    board.speaker_write(clip_bytes(VISUAL_BIT | 2, "Car ahead.", seconds=0.5) + clip_bytes(3, "Turn left.", seconds=0.5))
    board.run(6000)
    assert board.heard == ["Bicycle ahead.", "Turn left.", "Car ahead."]


def test_visual_clip_that_waits_too_long_is_dropped(board):
    board.connect()
    board.receive(HELLO)
    board.speaker_write(clip_bytes(1, "Route to Butler Library: 240 meters, about 3 minutes."))
    board.run(50)
    board.speaker_write(clip_bytes(VISUAL_BIT | 2, "Bicycle ahead."))
    board.run(8000)
    assert board.heard == ["Route to Butler Library: 240 meters, about 3 minutes."]
    assert (VISUAL_BIT | 2, "drop") in speech_events(board)


def test_emergency_interrupts_route_replays_and_visual_is_dropped(board):
    board.connect()
    board.receive(HELLO)
    board.speaker_write(clip_bytes(1, "Turn left onto Broadway.") + clip_bytes(VISUAL_BIT | 2, "Bicycle ahead."))
    board.run(500)
    board.urgent = True
    board.run(3000)
    board.urgent = False
    board.run(5000)
    assert board.heard == ["Turn left onto Broadway. (cut)", "EMERGENCY", "Turn left onto Broadway."]
    assert (VISUAL_BIT | 2, "drop") in speech_events(board)
    assert board.events("emergency") == [{"t": "emergency", "on": True}, {"t": "emergency", "on": False}]


def test_cancel_stops_the_clip_that_is_playing(board):
    board.connect()
    board.receive(HELLO)
    board.speaker_write(clip_bytes(1, "Turn right onto W 116th St.")
                        + clip_bytes(2, "Route to Low Library: 180 meters, about 2 minutes."))
    board.run(500)
    board.receive(b'{"t":"speech_cancel","ids":[1]}\n')
    board.run(6000)
    assert board.heard == ["Turn right onto W 116th St. (cut)", "Route to Low Library: 180 meters, about 2 minutes."]
    assert (1, "drop") in speech_events(board)


def test_clip_cancelled_before_it_arrives_is_never_played(board):
    board.connect()
    board.receive(HELLO)
    board.receive(b'{"t":"speech_cancel","ids":[5]}\n')
    board.speaker_write(clip_bytes(5, "Turn left."))
    board.run(2000)
    assert board.heard == []
    assert speech_events(board) == [(5, "drop")]


def test_disconnect_in_the_middle_of_a_clip_starts_clean(board):
    board.connect()
    board.receive(HELLO)
    board.speaker_write(clip_bytes(3, "Turn left onto Broadway.")[:5000])
    board.run(100)
    board.disconnect()
    board.run(100)
    board.connect()
    board.receive(HELLO)
    board.speaker_write(clip_bytes(4, "Turn left onto Broadway."))
    board.run(4000)
    assert board.heard == ["Turn left onto Broadway."]
    assert board.events("hello") == [{"t": "hello", "v": 2}, {"t": "hello", "v": 2}]


def test_old_app_without_hello_keeps_arrival_order_and_reports_nothing(board):
    board.connect()
    board.speaker_write(clip_bytes(VISUAL_BIT | 1, "Bicycle ahead.", seconds=0.5))
    board.run(50)
    board.speaker_write(clip_bytes(VISUAL_BIT | 2, "Car ahead.", seconds=0.5) + clip_bytes(3, "Turn left.", seconds=0.5))
    board.urgent = True
    board.run(2500)
    board.urgent = False
    board.run(5000)
    assert board.heard == ["Bicycle ahead. (cut)", "EMERGENCY", "Bicycle ahead.", "Car ahead.", "Turn left."]
    assert board.sent == []

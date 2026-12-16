import base64
import gzip
import json
from pathlib import Path

import pytest

TRACES = Path(__file__).parent / "traces"
EXPECTED = ["disconnect_destination", "late_visual", "old_firmware", "priority_emergency", "walk_local"]
PATHS = sorted(TRACES.glob("*.jsonl.gz"))


def load(path):
    with gzip.open(path, "rt", encoding="utf-8") as file:
        lines = [json.loads(line) for line in file if line.strip()]
    return lines[0], lines[1:]


# Replay BLE writes recorded by app tests in time order: SPEAKER bytes, RX messages, disconnect/reconnect, and board-side emergency alerts.
def replay(board, events, version):
    streams = {}
    hellos = 0
    board.connect()
    for event in events:
        board.run_until(event["t"] * 1000)
        op = event["op"]
        if op == "clip":
            streams[event["id"]] = base64.b64decode(event["stream"])
        elif op == "speaker":
            board.speaker_write(streams[event["id"]][event["start"]:event["end"]])
        elif op == "rx":
            if json.loads(event["line"]).get("t") == "hello":
                if version < 2:
                    continue                      # Older firmware does not recognize hello or reply, so the app uses the legacy protocol.
                hellos += 1
            board.receive(event["line"].encode())
        elif op == "disconnect":
            board.disconnect()
        elif op == "connect":
            board.connect()
        elif op == "emergency":
            board.urgent = event["on"]
    board.run(15000)
    return hellos


def test_all_traces_present():
    assert sorted(path.name.split(".")[0] for path in PATHS) == EXPECTED, "Run app/Tests/run_tests.sh first to generate the traces"


@pytest.mark.parametrize("path", PATHS, ids=[path.name.split(".")[0] for path in PATHS])
def test_trace(board, path, capsys):
    expect, events = load(path)
    version = expect.get("firmware_version", 2)
    hellos = replay(board, events, version)
    with capsys.disabled():
        print("\n{}: what the ESP32 speaker played".format(path.name.split(".")[0]))
        print(board.timeline())

    assert board.heard == expect["heard"]
    for text in expect.get("never", []):
        assert not any(heard.startswith(text) for heard in board.heard), text
    quiet = expect.get("quiet_after")
    if quiet:
        late = [output.label for output in board.outputs
                if output.started >= quiet["t"] * 1000 and output.label in quiet["texts"]]
        assert late == []
    if version >= 2:
        assert len(board.events("hello")) == hellos
        played = [message["id"] for message in board.events("speech") if message["state"] == "play"]
        ended = [message["id"] for message in board.events("speech") if message["state"] in ("done", "drop")]
        assert set(played) <= set(ended)
    else:
        assert board.sent == []

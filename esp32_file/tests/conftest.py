import sys
import types
from pathlib import Path

import pytest

FIRMWARE = Path(__file__).resolve().parents[1] / "firmware"
sys.path.insert(0, str(FIRMWARE))


# Stub the board-only machine module so drivers/*.py and nav_main.py can be imported on a computer.
class _Pin:
    IN = OUT = PULL_UP = PULL_DOWN = 0

    def __init__(self, *args, **kwargs):
        pass

    def value(self, *args):
        return 1


class _I2S:
    TX = RX = MONO = STEREO = 0

    def __init__(self, *args, **kwargs):
        raise OSError("Tests must replace drivers.speaker._open_output first")


_machine = types.ModuleType("machine")
_machine.Pin = _Pin
_machine.I2S = _I2S
_machine.UART = object
_machine.time_pulse_us = lambda *args, **kwargs: -1
sys.modules.setdefault("machine", _machine)


@pytest.fixture
def board(monkeypatch, tmp_path):
    from fakes import Board

    return Board(monkeypatch, tmp_path)

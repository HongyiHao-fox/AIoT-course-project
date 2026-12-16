"""Ordinal radar classifier and live JSON-lines sensor adapter."""

import argparse
import json
import math
from pathlib import Path
import sys
import time

import torch
from torch import nn

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "firmware"))
from risk.physics_features import calculate_physics
from risk.rules import classify_scene

CHECKPOINT = HERE / "model.pth"
CLASSES = {-1: "unknown", 0: "minor", 1: "moderate", 2: "emergency"}


def encode(target):
    physics = calculate_physics(target)
    distance = float(target["distance_m"])
    angle = abs(float(target["angle_deg"]))
    ttc = physics["radial_ttc_s"]
    ttc = 20.0 if ttc is None else min(ttc, 20.0)
    # Continuous features resolve small changes around annotation boundaries.
    return [
        math.tanh((distance - 2.5) / 2),
        math.tanh((distance - 4.5) / 2),
        math.tanh((angle - 20.5) / 5),
        math.tanh((angle - 45.5) / 5),
        math.tanh((ttc - 2) * 3),
        math.tanh((ttc - 4) * 3),
        float(target["approaching"] is True),
    ]


class RadarNet(nn.Module):
    def __init__(self):
        super().__init__()
        self.encoder = nn.Sequential(
            nn.Linear(7, 32), nn.ReLU(), nn.Linear(32, 32), nn.ReLU(),
            nn.Linear(32, 2),
        )

    def forward(self, targets, mask):
        logits = self.encoder(targets).masked_fill(~mask.unsqueeze(-1), -torch.inf)
        return logits.amax(dim=1)


def decode(logits):
    return torch.where(logits[:, 1] >= 0, 2, (logits[:, 0] >= 0).long())


def apply_emergency_rule(prediction, physical_risk):
    return 2 if physical_risk == 2 else prediction


def parse_payload(payload):
    """Adapt one already-extracted LD2451 payload, using the supplied layout."""
    if not payload:
        return {"t": "ld2451", "target_count": 0, "alarm": None, "targets": []}
    if len(payload) < 2 or len(payload) != 2 + payload[0] * 5:
        raise ValueError("LD2451 payload length mismatch")

    targets = []
    for offset in range(2, len(payload), 5):
        angle, distance, direction, speed, snr = payload[offset:offset + 5]
        targets.append({
            "angle_deg": angle - 0x80,
            "distance_m": distance,
            "approaching": {0: False, 1: True}.get(direction),
            "speed_kmh": speed,
            "snr": snr,
        })
    return {
        "t": "ld2451",
        "target_count": payload[0],
        "alarm": bool(payload[1]),
        "targets": targets,
    }


class LiveFusion:
    def __init__(self, model, near_cm, caution_cm, max_age_s):
        self.model = model
        self.near_cm = near_cm
        self.caution_cm = caution_cm
        self.max_age_s = max_age_s
        self.ultrasonic = {}

    @torch.inference_mode()
    def process(self, frame, now):
        kind = frame.get("t")
        if kind == "ultrasonic":
            sensor_id = frame["id"]
            cm = frame["cm"]
            if type(sensor_id) is not int or sensor_id not in (1, 2):
                raise ValueError("Expected ultrasonic id 1 or 2")
            if cm is not None and (
                type(cm) not in (int, float) or not math.isfinite(cm) or cm <= 0
            ):
                self.ultrasonic.pop(sensor_id, None)
                raise ValueError("Invalid ultrasonic distance")
            self.ultrasonic[sensor_id] = now, cm
            return None

        if kind not in (None, "ld2451"):
            raise ValueError("Unknown sensor type")
        if "payload_hex" in frame:
            frame = parse_payload(bytes.fromhex(frame["payload_hex"]))

        targets = frame["targets"]
        if not isinstance(targets, list) or frame["target_count"] != len(targets):
            raise ValueError("Target count mismatch")
        valid = []
        for target in targets:
            try:
                calculate_physics(target)
                if target["approaching"] is not None:
                    valid.append(target)
            except (KeyError, ValueError, TypeError, OverflowError):
                continue

        network = -1
        physics = classify_scene(valid)
        if valid:
            inputs = torch.tensor([[encode(target) for target in valid]])
            mask = torch.ones(inputs.shape[:2], dtype=torch.bool)
            network = int(decode(self.model(inputs, mask))[0])
        radar = apply_emergency_rule(network, physics)
        if len(valid) != len(targets) and radar != 2:
            radar = -1

        readings = {
            sensor_id: cm
            for sensor_id, (received, cm) in self.ultrasonic.items()
            if 0 <= now - received <= self.max_age_s
        }
        distances = [cm for cm in readings.values() if cm is not None]
        ultrasonic = -1
        if distances and self.near_cm is not None:
            nearest = min(distances)
            if nearest <= self.near_cm:
                ultrasonic = 2
            elif nearest <= self.caution_cm:
                ultrasonic = 1

        final = max(radar, ultrasonic)
        return {
            "risk": CLASSES[final],
            "radar_risk": CLASSES[radar],
            "network_risk": CLASSES[network],
            "physics_risk": CLASSES[physics],
            "ultrasonic_risk": CLASSES[ultrasonic],
            "ultrasonic_cm": readings,
            "target_count": len(targets),
            "alarm": frame.get("alarm"),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, default=CHECKPOINT)
    parser.add_argument("--near-cm", type=float)
    parser.add_argument("--caution-cm", type=float)
    parser.add_argument("--max-age-s", type=float, default=0.25)
    args = parser.parse_args()
    if (args.near_cm is None) != (args.caution_cm is None) or (
        args.near_cm is not None and
        not (0 < args.near_cm < args.caution_cm < math.inf)
    ):
        parser.error("Expected both thresholds with 0 < near-cm < caution-cm")
    if not 0 < args.max_age_s < math.inf:
        parser.error("max-age-s must be positive and finite")

    torch.set_num_threads(1)
    model = RadarNet()
    model.load_state_dict(torch.load(args.model, map_location="cpu", weights_only=True))
    fusion = LiveFusion(model.eval(), args.near_cm, args.caution_cm, args.max_age_s)
    for line in sys.stdin:
        if not line.strip():
            continue
        try:
            result = fusion.process(json.loads(line), time.monotonic())
        except (ValueError, KeyError, TypeError, AttributeError, OverflowError) as error:
            result = {"risk": CLASSES[-1], "error": str(error)}
        if result is not None:
            print(json.dumps(result, ensure_ascii=False, allow_nan=False), flush=True)


if __name__ == "__main__":
    main()

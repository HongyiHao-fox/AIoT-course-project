"""LD2451 target inference, risk rules, and ultrasonic distance classification."""

from array import array
import math

from risk.physics_features import calculate_physics
from risk.rules import classify_scene

LEVELS = {-1: "unknown", 0: "minor", 1: "moderate", 2: "emergency"}
MAX_AGE_MS = 250
MODEL_WEIGHTS_PATH = "/risk/dual_radar_f32.bin"

try:
    from math import tanh
except ImportError:  # Some MicroPython builds omit hyperbolic functions.
    def tanh(x):
        exp_term = math.exp(-2 * abs(x))
        magnitude = (1 - exp_term) / (1 + exp_term)
        return -magnitude if x < 0 else magnitude


def load_layers(path):
    # Match PyTorch Linear: store each layer's row-major float32 weights, followed by its bias.
    layers = []
    with open(path, "rb") as source:
        for inputs, outputs in ((7, 32), (32, 32), (32, 2)):
            size = (inputs + 1) * outputs * 4
            data = source.read(size)
            if len(data) != size:
                raise ValueError("Incomplete model weights")
            layers.append((array("f", data), inputs, outputs))
        if source.read(1):
            raise ValueError("Model weight size does not match RadarNet")
    return layers


def predict_target(layers, target, ttc):
    distance = target["distance_m"]
    angle = abs(target["angle_deg"])
    ttc = 20.0 if ttc is None else min(20.0, ttc)
    values = [
        tanh((distance - 2.5) / 2), tanh((distance - 4.5) / 2),
        tanh((angle - 20.5) / 5), tanh((angle - 45.5) / 5),
        tanh((ttc - 2) * 3), tanh((ttc - 4) * 3),
        float(target["approaching"]),
    ]
    for index, (params, inputs, outputs) in enumerate(layers):
        result = []
        for row in range(outputs):
            score = params[inputs * outputs + row]
            offset = row * inputs
            for col in range(inputs):
                score += params[offset + col] * values[col]
            result.append(max(0.0, score) if index < 2 else score)
        values = result
    if values[1] >= 0:
        return 2
    return int(values[0] >= 0)


def radar_levels(layers, targets):
    valid = []
    network = -1
    for target in targets:
        try:
            physics = calculate_physics(target)
        except (KeyError, TypeError, ValueError, OverflowError):
            continue
        if target["approaching"] is None:
            continue
        valid.append(target)
        # Decode the highest level per target by taking the maximum of its two scores.
        network = max(network, predict_target(layers, target, physics["radial_ttc_s"]))
    radar = 2 if classify_scene(valid) == 2 else network
    if radar != 2 and len(valid) != len(targets):
        radar = -1
    return network, radar


def ultrasonic_level(distances, near_cm, caution_cm):
    valid = [cm for cm in distances if cm is not None]
    if valid:
        nearest = min(valid)
        if nearest <= near_cm:
            return 2
        if nearest <= caution_cm:
            return 1
    return -1      # Match dual_radar: ultrasonic readings raise the risk level only at close range.

import numpy as np
import torch

from dual_radar import CHECKPOINT, CLASSES, RadarNet, decode, encode
from risk.rules import classify_target

# Compare the risk network with the rule-based check on every integer radar reading in this range.
# The rules are only a reference, so this measures consistency and not real-world accuracy.
DISTANCES_M = range(1, 21)
ANGLES_DEG = range(-60, 61)
SPEEDS_KMH = range(0, 61)


def main():
    targets = [
        {"distance_m": d, "angle_deg": a, "speed_kmh": v, "approaching": approaching}
        for d in DISTANCES_M for a in ANGLES_DEG for v in SPEEDS_KMH for approaching in (True, False)
    ]
    rules = np.array([classify_target(target) for target in targets])

    model = RadarNet()
    model.load_state_dict(torch.load(CHECKPOINT, map_location="cpu", weights_only=True))
    model.eval()
    inputs = torch.tensor([encode(target) for target in targets]).unsqueeze(1)
    with torch.inference_mode():
        network = decode(model(inputs, torch.ones(inputs.shape[:2], dtype=torch.bool))).numpy()

    print(f"Readings: {len(targets)}, agreement: {np.mean(network == rules):.1%}")
    for level in (0, 1, 2):
        row = [int(np.sum((rules == level) & (network == other))) for other in (0, 1, 2)]
        print(f"Rule {CLASSES[level]:<9} -> network minor/moderate/emergency: {row}, agreement {row[level] / sum(row):.1%}")

    missed = (rules == 2) & (network != 2)
    near = np.array([target["distance_m"] <= 2 for target in targets])
    print(f"Emergencies missed by the network alone: {missed.sum() / np.sum(rules == 2):.1%}, "
          f"of which at 1-2 m: {np.sum(missed & near) / missed.sum():.1%}")


if __name__ == "__main__":
    main()

import math

CLASSES = {
    -1: "UNKNOWN",
    0: "LOW",
    1: "MEDIUM",
    2: "HIGH"
}


def classify_target(target):

    d = target.get("distance_m")
    a = target.get("angle_deg")
    v = target.get("speed_kmh")
    approaching = target.get("approaching")

    if any(x is None for x in [d, a, v]):
        return -1

    if not all(math.isfinite(x) for x in [d, a, v]):
        return -1

    if d <= 0 or v < 0:
        return -1

    if approaching is None:
        return -1

    angle = abs(a)

    speed_mps = v / 3.6

    ttc = math.inf

    if approaching and speed_mps > 0:

        ttc = d / speed_mps

    # Forward region
    if angle <= 20:

        if d <= 2 or ttc <= 2:
            return 2

        if d <= 4 or ttc <= 4:
            return 1

        return 0

    # Side-forward region
    if angle <= 45:

        if d <= 2 and approaching:
            return 2

        if d <= 4 or ttc <= 4:
            return 1

        return 0

    # Other detected directions
    if d <= 2 and approaching:
        return 1

    return 0


def classify_scene(targets):

    if not targets:
        return -1

    labels = [
        classify_target(t)
        for t in targets
    ]

    if 2 in labels:
        return 2

    if -1 in labels:
        return -1

    return max(labels)


if __name__ == "__main__":

    examples = [
        {
            "distance_m": 6,
            "angle_deg": 5,
            "speed_kmh": 14,
            "approaching": True
        },
        {
            "distance_m": 12,
            "angle_deg": 10,
            "speed_kmh": 14,
            "approaching": True
        },
        {
            "distance_m": 12,
            "angle_deg": 10,
            "speed_kmh": 14,
            "approaching": False
        }
    ]

    for target in examples:

        print(
            target,
            CLASSES[classify_target(target)]
        )

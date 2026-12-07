import math


FEATURE_NAMES = [
    "distance_m",
    "angle_deg",
    "speed_kmh",
    "approaching",
    "radial_ttc",
    "horizontal_position",
    "forward_distance",
    "signed_closing_speed"
]


def calculate_physics(t):

    d = float(t["distance_m"])
    a = float(t["angle_deg"])
    v_kmh = float(t["speed_kmh"])
    approaching = t["approaching"]

    if not all(math.isfinite(x) for x in [d,a,v_kmh]):
        raise ValueError("Invalid radar measurement")

    if d <= 0 or v_kmh < 0:
        raise ValueError("Invalid distance or speed")

    if approaching is not None and type(approaching) is not bool:
        raise ValueError("Invalid approaching field")

    v = v_kmh / 3.6

    theta = math.radians(a)

    x = d * math.sin(theta)
    z = d * math.cos(theta)

    ttc = None

    if approaching is True and v > 0:
        ttc = d / v

    if approaching is True:
        closing_speed = v

    elif approaching is False:
        closing_speed = -v

    else:
        closing_speed = 0.0

    return {
        "radial_ttc_s": ttc,
        "horizontal_m": x,
        "forward_m": z,
        "closing_speed_mps": closing_speed
    }


def encode_target(t):

    p = calculate_physics(t)

    approaching = t["approaching"]

    direction = (
        -1.0 if approaching is None
        else float(approaching)
    )

    ttc = p["radial_ttc_s"]

    # Limit TTC to 20 seconds for neural input.
    # Direction feature distinguishes unknown/receding.

    ttc_feature = (
        20.0 if ttc is None
        else min(ttc, 20.0)
    )

    return [
        float(t["distance_m"]) / 100.0,

        float(t["angle_deg"]) / 90.0,

        float(t["speed_kmh"]) / 255.0,

        direction,

        ttc_feature / 20.0,

        p["horizontal_m"] / 100.0,

        p["forward_m"] / 100.0,

        p["closing_speed_mps"] / (255.0 / 3.6)
    ]


if __name__ == "__main__":

    target = {
        "distance_m": 6,
        "angle_deg": -10,
        "speed_kmh": 18,
        "approaching": True
    }

    print("Physical features:")
    print(calculate_physics(target))

    print("\nNeural network input:")
    print(encode_target(target))

    print("\nInput dimensions:", len(encode_target(target)))

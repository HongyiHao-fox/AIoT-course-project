"""Press F5 in Thonny to run live navigation and print the I2S1 format before each speaker playback."""

import os

from drivers import speaker
import nav_main


# From ESP-IDF esp32s3/soc/reg_base.h and i2s_reg.h: I2S1 base address plus TX_CONF offset.
TX_CONF = 0x6002D000 + 0x24


def run():
    info = os.uname()
    if "ESP32S3" not in info.machine.upper().replace("-", "") or speaker.I2S_ID != 1:
        raise ValueError("This diagnostic requires an ESP32-S3 with the speaker on I2S1")
    from machine import mem32

    open_output = speaker._open_output

    def open_with_trace(rate, channels):
        output = open_output(rate, channels)
        try:
            conf = mem32[TX_CONF]
            print("I2S1 TX  rate={} ch={} order={} bytes={} left_align={} conf=0x{:08x}".format(
                rate, channels, "LSB" if conf & (1 << 18) else "MSB",
                "big" if conf & (1 << 7) else "little", (conf >> 15) & 1, conf,
            ))
        except BaseException:
            output.deinit()
            raise
        return output

    print(info)
    speaker._open_output = open_with_trace
    try:
        nav_main.main()
    finally:
        speaker._open_output = open_output


if __name__ == "__main__":
    run()

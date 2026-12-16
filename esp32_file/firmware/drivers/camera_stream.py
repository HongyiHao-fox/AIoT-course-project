"""Capture GC0308 RGB565 frames on the Freenove ESP32-S3 CAM and send them over NavAid BLE."""

import time

WIDTH = 160
HEIGHT = 120
FRAME_BYTES = WIDTH * HEIGHT * 2


def configure_camera(camera):
    """Initialize the GC0308 using the Freenove ESP32-S3 CAM pin mapping."""
    camera.deinit()
    camera.configure(
        pin_pwdn=-1,
        pin_reset=-1,
        pin_xclk=15,
        pin_sscb_sda=4,
        pin_sscb_scl=5,
        pin_d7=16,
        pin_d6=17,
        pin_d5=18,
        pin_d4=12,
        pin_d3=10,
        pin_d2=8,
        pin_d1=9,
        pin_d0=11,
        pin_vsync=6,
        pin_href=7,
        pin_pclk=13,
        xclk_freq_hz=10000000,
        ledc_timer=0,
        ledc_channel=0,
        pixel_format=camera.PIXFORMAT_RGB565,
        frame_size=camera.FRAMESIZE_QQVGA,
        jpeg_quality=25,
        fb_count=1,
        grab_mode=0,
        fb_location=0,
        flash_led=0,
    )
    if not camera.init():
        raise OSError("Camera initialization failed")


def _read_frame(camera):
    frame = camera.capture()
    if not frame or len(frame) != FRAME_BYTES:
        raise OSError("Camera did not return a full RGB565 frame")
    return frame


def capture_frame():
    """Capture a 160 × 120 RGB565 frame and return 38,400 bytes."""
    import camera

    try:
        configure_camera(camera)
        return bytes(_read_frame(camera))
    finally:
        camera.deinit()


class BLEVideoStream:
    """Send at most one packet per main-loop poll, leaving time to handle buttons and UART."""

    def __init__(self, nav):
        self.nav = nav
        self.camera = None
        self.session = None
        self.frame = None
        self.frame_id = 0
        self.offset = 0
        self.retry_at = None
        self.retries = 0

    def close(self):
        self.frame = None
        self.retry_at = None
        self.retries = 0
        if self.camera is not None:
            camera = self.camera
            self.camera = None
            camera.deinit()

    def poll(self):
        """Capture continuously while connected; return True after the final packet of a frame is submitted to BLE."""
        if self.session != self.nav.session or self.nav.conn is None:
            self.close()
            self.session = self.nav.session
        if self.nav.conn is None:
            return False
        now = time.ticks_ms()
        if self.retry_at is not None and time.ticks_diff(now, self.retry_at) < 0:
            return False
        self.retry_at = None

        try:
            if self.camera is None:
                import camera
                self.camera = camera
                configure_camera(camera)
            if self.frame is None:
                self.frame = memoryview(_read_frame(self.camera))
                self.frame_id = (self.frame_id + 1) & 0xffff
                self.offset = 0
            self.offset += self.nav.send_video_chunk(
                self.frame, self.frame_id, self.offset, self.session,
            )
        except (OSError, MemoryError, ImportError) as error:
            if self.frame is not None and self.retries < 3:
                # Keep the offset and retry the same packet later if the BLE queue is temporarily full.
                self.retries += 1
                self.retry_at = time.ticks_add(now, 50)
            else:
                print("Camera or BLE unavailable, will capture again shortly", error)
                self.close()
                self.retry_at = time.ticks_add(now, 1000)
            return False

        self.retries = 0
        if self.offset == len(self.frame):
            self.frame = None
            return True
        return False

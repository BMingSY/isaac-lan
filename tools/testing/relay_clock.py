"""One clock for the relay, recording boundaries and guest clock anchors."""

import time


def relay_time():
    # Guest uptime can be slewed by the OS while the Windows game keeps
    # advancing in real milliseconds. Still check the two anchors per run.
    if hasattr(time, "CLOCK_MONOTONIC_RAW"):
        return time.clock_gettime(time.CLOCK_MONOTONIC_RAW)
    return time.monotonic()

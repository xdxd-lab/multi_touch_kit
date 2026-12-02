"""Environment passed to the isolated release build and loopback CLI child."""
import os


def child_environment(base=None):
    env = dict(os.environ if base is None else base)
    env.pop("MTK_TEST_SIMULATE_GRANT", None)
    env["MTK_CALIBRATION"] = "off"
    return env

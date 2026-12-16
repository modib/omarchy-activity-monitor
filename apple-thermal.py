"""Read Apple Silicon thermal and GPU telemetry without blocking the bar."""
import json
import os
from pathlib import Path
import re
import sys


def read(path):
    # The override can point at a user-selected file. Never wait on a FIFO
    # or read more than one small sysfs attribute.
    try:
        with open(path, "rb", buffering=0,
                  opener=lambda p, flags: os.open(p, flags | os.O_NONBLOCK)) as f:
            data = f.read(16385)
        if data and len(data) <= 16384:
            return data.decode("ascii").strip()
    except (OSError, UnicodeError, ValueError):
        pass
    return ""


def value(path):
    raw = read(path)
    return int(raw) if raw.isdecimal() and len(raw) <= 10 else -1


def hottest(paths):
    peak = max((value(p) for p in paths), default=-1)
    return peak / 1000 if peak > 0 else -1


def sample(root=Path("/sys/class"), card="", override=""):
    thermal = root / "thermal"
    cpu = hottest(z / "temp" for z in thermal.glob("thermal_zone*")
                  if read(z / "type").startswith("cpu-"))
    clusters = []
    for device in thermal.glob("cooling_device*"):
        match = re.fullmatch(r"cpufreq-cpu(\d+)", read(device / "type"))
        if match:
            clusters.append((int(match[1]), value(device / "cur_state")))

    fans = []
    gpu = -1
    hw = next((d for d in (root / "hwmon").glob("hwmon*")
               if read(d / "name") == "macsmc_hwmon"), None)
    if hw:
        labels = [(p.with_name(p.name.replace("_label", "_input")), read(p))
                  for p in hw.glob("temp*_label")]
        if cpu < 0:
            cpu = hottest(p for p, label in labels if label == "SoC Die Temperature")
        gpu = hottest(p for p, label in labels if label.startswith("GPU "))

        # Keep the sysfs channel number even when an earlier fan disappears.
        indices = {int(m[1]) for p in hw.glob("fan*")
                   if (m := re.fullmatch(r"fan([1-9]\d*)_(?:input|target)", p.name))}
        for index in sorted(indices):
            fans.append(dict(index=index, rpm=value(hw / f"fan{index}_input"),
                             target=value(hw / f"fan{index}_target")))

    agx = ""
    if re.fullmatch(r"card\d+", card):
        agx = read(root / "drm" / card / "device" / "agx_stats")
    return dict(cpu=cpu, gpu=gpu, fans=fans, agx=agx,
                states=[state for _, state in sorted(clusters)],
                override=value(override) if override else -1)


if __name__ == "__main__":
    print(json.dumps(sample(card=sys.argv[1] if len(sys.argv) > 1 else "",
                            override=sys.argv[2] if len(sys.argv) > 2 else "")))

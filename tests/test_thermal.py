"""Offline sensor fixtures. No access to host telemetry is needed."""
import os
from pathlib import Path
import runpy
import tempfile
import unittest

sample = runpy.run_path(str(Path(__file__).resolve().parents[1] / "apple-thermal.py"))["sample"]


class ThermalTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.hw = self.root / "hwmon/hwmon17"
        self.hw.mkdir(parents=True)
        (self.hw / "name").write_text("macsmc_hwmon\n")

    def test_fanless_and_no_sensors(self):
        self.assertEqual(sample(self.root), dict(cpu=-1, gpu=-1, fans=[], states=[],
                                                 agx="", override=-1))

    def test_fan_count_and_sparse_channels(self):
        (self.hw / "fan1_input").write_text("0\n")
        self.assertEqual(sample(self.root)["fans"], [dict(index=1, rpm=0, target=-1)])
        (self.hw / "fan2_input").write_text("2345")
        (self.hw / "fan2_target").write_text("2500")
        (self.hw / "fan1_target").write_text("unavailable")
        self.assertEqual(sample(self.root)["fans"], [dict(index=1, rpm=0, target=-1),
                                                    dict(index=2, rpm=2345, target=2500)])
        (self.hw / "fan1_input").unlink()
        self.assertEqual(sample(self.root)["fans"][0], dict(index=1, rpm=-1, target=-1))
        (self.hw / "fan1_target").unlink()
        self.assertEqual(sample(self.root)["fans"], [dict(index=2, rpm=2345, target=2500)])

    def thermal(self, path, label, key, value):
        d = self.root / "thermal" / path
        d.mkdir(parents=True)
        (d / "type").write_text(label + "\n")
        (d / key).write_text(value)

    def test_cluster_sort_and_partial_dropout(self):
        for i, (name, state) in enumerate([("cpu12", "1"), ("cpu4", ""), ("cpu0", "0"),
                                            ("cpu8", "2"), ("cpu-other", "9")]):
            self.thermal(f"cooling_device{i}", "cpufreq-" + name, "cur_state", state)
        self.assertEqual(sample(self.root)["states"], [0, -1, 2, 1])

    def test_hotspots_and_die_fallback(self):
        for n, (label, raw) in enumerate([("SoC Die Temperature", "42125"), ("GPU A", "47125"),
                                          ("GPU B", "47000"), ("GPU C", "bad"), ("SSD", "60000")]):
            (self.hw / f"temp{n}_label").write_text(label)
            (self.hw / f"temp{n}_input").write_text(raw)
        self.assertEqual(sample(self.root)["cpu"], 42.125)
        self.assertEqual(sample(self.root)["gpu"], 47.125)
        for i, temp in enumerate(["0", "57250", "57000", "-273150", ""]):
            self.thermal(f"thermal_zone{i}", f"cpu-{i}", "temp", temp)
        (self.hw / "name").unlink()
        self.assertEqual(sample(self.root)["cpu"], 57.25)
        self.assertEqual(sample(self.root)["gpu"], -1)

    def test_agx_independent_of_smc(self):
        (self.hw / "name").unlink()
        dev = self.root / "drm/card12/device"
        dev.mkdir(parents=True)
        stats = dev / "agx_stats"
        stats.write_text("util4 5\n")
        self.assertEqual(sample(self.root, "card12")["agx"], "util4 5")
        self.assertEqual(sample(self.root, "../drm/card12")["agx"], "")
        stats.unlink()
        self.assertEqual(sample(self.root, "card12")["agx"], "")

    def test_override_handles_zero_partial_files_and_fifo(self):
        src = self.root / "custom rpm"
        for data, expected in [(b"0\n", 0), (b"1200", 1200), (b"", -1), (b"bad", -1),
                               (b"\xff", -1), (b"-5", -1), (b"1" * 20000, -1)]:
            src.write_bytes(data)
            self.assertEqual(sample(self.root, override=src)["override"], expected)
        src.unlink()
        os.mkfifo(src)
        self.assertEqual(sample(self.root, override=src)["override"], -1)


if __name__ == "__main__":
    unittest.main()

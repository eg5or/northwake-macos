"""Offline checks for the benchmark harness. No compiler, desktop or VPN required."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import runpy
import statistics
import subprocess
import tempfile
import unittest
from unittest.mock import patch


RUN = runpy.run_path(str(Path(__file__).with_name("run.py")))
STATUS = "groups=2 nodes=196 connected=synthetic visible=15/15 rates=15 samplerLoops=1 valid=true"


def sample(percent):
    return (STATUS + "\n" +
            f"wallSeconds=15.0000 cpuSeconds={percent * 0.15:.5f} meanCPU={percent:.3f}%\n" +
            "perSecond=" + ",".join([f"{percent:.2f}"] * 15) + "\n")


class TestWindowRunner(unittest.TestCase):
    def test_schedule(self):
        self.assertEqual(list(RUN["schedule"](2, False)), ["candidate"] * 2)
        self.assertEqual(list(RUN["schedule"](4, True)),
                         ["baseline", "candidate", "candidate", "baseline"] * 2)

    def test_published_comparison_can_be_recomputed_from_the_recorded_samples(self):
        path = Path(__file__).with_name("0.1.0-vs-0.1.4.json")
        data = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(set(data), {"format", "unit", "samples", "medianCPU"})
        self.assertEqual(data["format"], 1)
        self.assertEqual(data["unit"], "percent of one logical CPU")
        samples = data["samples"]
        self.assertEqual([x["source"] for x in samples], list(RUN["schedule"](4, True)))
        for item in samples:
            self.assertEqual(set(item), {"source", "wallSeconds", "cpuSeconds", "meanCPU", "perSecond"})
            self.assertTrue(14.95 <= item["wallSeconds"] <= 15.25)
            self.assertEqual(len(item["perSecond"]), 15)
            self.assertTrue(all(0 <= n < float("inf") for n in item["perSecond"]))
            self.assertAlmostEqual(item["meanCPU"], 100 * item["cpuSeconds"] / item["wallSeconds"],
                                   delta=0.001)
        for label, expected in (("baseline", 33.59), ("candidate", 1.87)):
            values = [x["meanCPU"] for x in samples if x["source"] == label]
            median = statistics.median(values)
            self.assertEqual(round(median, 4), data["medianCPU"][label])
            self.assertEqual(round(median, 2), expected)

    def test_partial_or_inconsistent_sample_is_rejected(self):
        good = sample(10)
        parsed = RUN["read_sample"](good)
        self.assertEqual(parsed["meanCPU"], 10)
        self.assertEqual(parsed["perSecond"], [10] * 15)
        for before, after in (("visible=15", "visible=14"), ("rates=15", "rates=16"),
                              ("samplerLoops=1", "samplerLoops=2"), ("valid=true", "valid=false"),
                              ("nodes=196", "nodes=197"), ("=15.0000", "=16.0000"),
                              ("cpuSeconds=1.50000", "cpuSeconds=0.10000"),
                              ("10.00,", ""), ("10.000%", "NaN%"), (STATUS, STATUS + "\n" + STATUS)):
            with self.subTest(field=before), self.assertRaises(ValueError):
                RUN["read_sample"](good.replace(before, after, 1))

    def exercise(self, folder, outputs, *, build_only=False, report=None):
        benchmark = RUN["benchmark"]
        prepared = []

        def prepare(root, work):
            prepared.append(root)
            return [root], {"HOME": "private-home"}, work

        def invoke(args, **kwargs):
            self.assertEqual(prepared, ["before", "after"])
            self.assertEqual(kwargs["timeout"], 40)
            return subprocess.CompletedProcess(args, 0, stdout=next(outputs))

        with patch.dict(benchmark.__globals__, {"prepare": prepare}), \
                patch("subprocess.run", side_effect=invoke) as launch, \
                patch("time.sleep"), redirect_stdout(io.StringIO()):
            benchmark("after", 2, Path(folder), build_only=build_only, baseline="before", report=report)
        return prepared, [call.args[0][0] for call in launch.call_args_list]

    def test_build_only_never_opens_a_panel(self):
        with tempfile.TemporaryDirectory() as folder:
            roots, calls = self.exercise(folder, iter([]), build_only=True)
            self.assertEqual(roots, ["before", "after"])
            self.assertEqual(calls, [])

    def test_pairing_medians_and_report_minimization(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / "samples.json"
            outputs = ("private-log\n" + sample(n) for n in (30, 2, 4, 34))
            _, calls = self.exercise(folder, outputs, report=report)
            self.assertEqual(calls, ["before", "after", "after", "before"])
            text = report.read_text(encoding="utf-8")
            self.assertNotIn("private", text)
            self.assertNotIn(folder, text)
            result = json.loads(text)
            self.assertEqual(result["medianCPU"], {"baseline": 32, "candidate": 3})
            self.assertEqual([x["meanCPU"] for x in result["samples"]], [30, 2, 4, 34])

    def test_incomplete_pairs_leave_no_report(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / "samples.json"
            with self.assertRaises(ValueError):
                self.exercise(folder, iter([sample(32), ""]), report=report)
            self.assertFalse(report.exists())

    def test_no_overwrite_even_if_another_process_creates_the_report(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / "samples.json"
            report.write_text("existing", encoding="utf-8")
            with self.assertRaises(FileExistsError):
                self.exercise(folder, iter([sample(1)] * 4), report=report)
            self.assertEqual(report.read_text(encoding="utf-8"), "existing")

    def test_offline_guard_detects_unreviewed_transport_changes(self):
        fixture = "func connect(to server: ProxyConfig, forceTransportRefresh: Bool = false) {"
        self.assertIn("OfflineIsolation.reject()", RUN["offline_manager"](fixture))
        for source in ("", fixture * 2, fixture + " func beginConnect() {}"):
            with self.assertRaises(ValueError):
                RUN["offline_manager"](source)


if __name__ == "__main__":
    unittest.main()

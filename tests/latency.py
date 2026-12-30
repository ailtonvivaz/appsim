"""Warm control latency on an isolated, non-animating UIKit fixture."""
import json
import math
import os
import statistics
import time
import unittest

from lifecycle import ROOT, EngineCase, node


class Latency(EngineCase):
    def test_interactive_budget(self):
        run = self.launch().ready()
        budgets = {"geometry": 15, "tree": 30, "shot": 100}
        samples = {command: [] for command in budgets}
        for iteration in range(35):
            if iteration % 10 == 0:
                run.manage("renew", ticket=self.client.reserve())
            for command in samples:
                start = time.perf_counter_ns()
                result = run.call(command)
                elapsed = (time.perf_counter_ns() - start) / 1e6
                if command == "tree":
                    self.assertEqual(node(result, "count")["label"], "0")
                elif command == "shot":
                    self.assertTrue(result["data"].startswith(b"\x89PNG"))
                else:
                    self.assertGreater(result["geometry"]["width"], 0)
                if iteration >= 5:
                    samples[command].append(elapsed)
        report = {}
        rows = ["| Operation | Median ms | p95 ms | Median limit ms |",
                "| --- | ---: | ---: | ---: |"]
        for command, timings in samples.items():
            median = statistics.median(timings)
            p95 = sorted(timings)[math.ceil(.95 * len(timings)) - 1]
            report[command] = dict(median_ms=median, p95_ms=p95, count=len(timings),
                                   budget_ms=budgets[command])
            rows.append(f"| {command} | {median:.2f} | {p95:.2f} | {budgets[command]} |")
        (ROOT / "build/latency.json").write_text(json.dumps(report, indent=2) + "\n")
        print("\n".join(rows))
        if path := os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(path, "a") as output:
                print("\n".join(rows), file=output)
        for command, metrics in report.items():
            with self.subTest(command=command):
                self.assertLess(metrics["median_ms"], metrics["budget_ms"])


if __name__ == "__main__":
    unittest.main()

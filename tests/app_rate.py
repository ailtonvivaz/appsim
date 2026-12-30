"""App drawing and video cadence are independently controlled."""
import time
import unittest

from fidelity import VideoCase
from lifecycle import Client, EngineError, Run, node, until


class AppRate(VideoCase):
    def test_contract(self):
        run = self.launch().ready()
        self.assertIn("app_rate", run.call("hello")["commands"])
        self.assertEqual(run.manage("status")["app_rate"], 0)
        for role in ("driver", "observer"):
            grant = run.manage("grant", args={"role": role})
            reader = Run(Client(self.client.executable, grant["auth"]), run.target, self.root)
            try:
                if role == "observer":
                    with self.assertRaisesRegex(EngineError, "denied"):
                        reader.call("app_rate", {"fps": 0})
                else:
                    for fps in (60, 0, 30, 45):
                        self.assertEqual(reader.call("app_rate", {"fps": fps}), {"fps": fps})
            finally:
                reader.disconnect()
        for args in [{}, {"fps": 30, "scale": 1}] + [
            {"fps": value} for value in [-1, 1, 29, 61, 30.0, True, "30", None]
        ]:
            with self.assertRaisesRegex(EngineError, "invalid_request"):
                run.call("app_rate", args)
        with self.assertRaisesRegex(EngineError, "invalid_request"):
            run.call("app_rate", {"fps": 30}, self.client.reserve())
        self.assertEqual(run.manage("status")["app_rate"], 45)
        with self.stream(run) as (proc, _):
            self.frame(proc)
            run.call("stream_rate", {"fps": 1})
            self.assertEqual(run.manage("status")["app_rate"], 45)
        run.disconnect()
        self.assertEqual(run.manage("status")["app_rate"], 45)

    def test_launch_and_relaunch(self):
        args = self.inspect("drawing")
        for fps in (29, 61, None):
            with self.assertRaisesRegex(EngineError, "invalid_request"):
                self.client.manage("launch", args=dict(args, app_rate=fps), ticket=self.client.reserve())
        run = self.track(self.client.manage("launch", args=dict(args, app_rate=60),
                                            ticket=self.client.reserve())).ready()
        self.assertEqual(run.manage("status")["app_rate"], 60)
        run.call("app_rate", {"fps": 30})
        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited")
        until(run.observer.gone)
        del args["name"]
        target = run.manage("relaunch", args=args, ticket=self.client.reserve())
        self.runs.remove(run)
        run = self.track(target).ready()
        self.assertEqual(run.manage("status")["app_rate"], 30)

        def counts():
            return tuple(map(int, node(run.call("tree"), "count")["label"].split()))

        def sample():
            time.sleep(0.3)
            ticks, paints, maximum = counts()
            time.sleep(2)
            end, drawn, screen = counts()
            self.assertEqual(maximum, screen)
            return end - ticks, drawn - paints, maximum

        paced, limited, maximum = sample()
        self.assertEqual(run.call("app_rate", {"fps": 0}), {"fps": 0})
        normal, restored, screen = sample()
        self.assertEqual(maximum, screen)
        self.assertGreater(normal, 90)
        self.assertAlmostEqual(paced / normal, 1, delta=0.15)
        self.assertGreater(limited, 45)
        self.assertLessEqual(limited, 64)
        self.assertGreater(restored, normal * 0.85)
        self.assertEqual(run.manage("status")["app_rate"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)

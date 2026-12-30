"""Check that device and network settings follow the correct generation."""
import plistlib
import subprocess
import unittest

from lifecycle import EngineCase, EngineError, until


class Profiles(EngineCase):
    def stop(self, run):
        run.disconnect()
        run.manage("stop")
        state = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        self.assertEqual(state["cleanup"], "complete")
        until(run.observer.gone)

    def relaunch(self, run, **changes):
        args = self.inspect()
        args.pop("name")
        reply = run.manage("relaunch", args=dict(args, **changes), ticket=self.client.reserve())
        self.assertEqual(reply["instance"], run.target["instance"])
        self.assertNotEqual(reply["generation"], run.target["generation"])
        self.runs.remove(run)
        return self.track(reply).ready()

    def check_environment(self, run, **settings):
        for report in (run.manage("status"), run.call("hello")):
            self.assertEqual({k: report[k] for k in settings}, settings)
        bundle = self.root / "instances" / run.target["instance"] / "app.app"
        signed = subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", bundle],
                                check=True, capture_output=True)
        grants = plistlib.loads(signed.stdout) if signed.stdout else {}
        expected = {"com.apple.security.network.client": True} if settings["loopback_port"] else {}
        self.assertEqual(grants, expected)
        width = 393 if settings["profile"] == "iphone-15-pro" else 402
        self.assertEqual(run.call("geometry")["geometry"]["width"], width)

    def test_launch_clone_and_replace_offline_exception(self):
        initial = dict(profile="iphone-15-pro", language="pt-BR", offline=True, loopback_port=59011)
        run = self.track(self.client.manage("launch", args=dict(self.inspect(), **initial),
                                            ticket=self.client.reserve())).ready()
        self.check_environment(run, **initial)
        self.stop(run)
        other = self.track(run.manage("clone", args={"name": "other", "include_data": True},
                                      ticket=self.client.reserve()))
        clone = self.relaunch(other)
        self.check_environment(clone, **initial)
        rebound = self.relaunch(run, offline=True, loopback_port=59012)
        self.check_environment(rebound, **dict(initial, loopback_port=59012))
        self.stop(rebound)
        reopened = self.relaunch(rebound, profile="iphone-17-pro", offline=True)
        self.check_environment(reopened, profile="iphone-17-pro", language="pt-BR",
                               offline=True, loopback_port=None)
        self.check_environment(clone, **initial)
        self.stop(reopened)
        final = self.relaunch(reopened, language="en-US", offline=False)
        self.check_environment(final, profile="iphone-17-pro", language="en-US",
                               offline=False, loopback_port=None)

    def test_invalid_options_never_allocate_an_instance(self):
        for invalid in ({"profile": 17}, {"profile": "ipad"}, {"offline": 1},
                        {"language": ""}, {"language": "fr"}, {"language": ["en-US"]},
                        {"loopback_port": 9000}, {"offline": False, "loopback_port": 1}):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(EngineError, "^invalid_request$"):
                self.client.manage("launch", args=dict(self.inspect(), **invalid),
                                   ticket=self.client.reserve())
        self.assertEqual(self.client.manage("list"), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)

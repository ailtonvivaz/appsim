"""Check simulated permission lifetimes with disposable offline app instances."""
import json
import secrets
import unittest

from lifecycle import ROOT, EngineCase, EngineError, node, until


class PermissionStore(unittest.TestCase):
    def test_native_store(self):
        import subprocess
        import tempfile
        from pathlib import Path
        with tempfile.TemporaryDirectory(prefix="appsim-permissions-") as root:
            program = Path(root) / "check"
            subprocess.run([
                "xcrun", "--sdk", "macosx", "clang", "-fobjc-arc", "-O2", "-Wall",
                "-Wextra", "-Werror", "-framework", "Foundation", ROOT / "native/permission_store.m",
                ROOT / "native/state_file.m", ROOT / "tests/permission_store.m", "-o", program,
            ], check=True, timeout=60)
            subprocess.run([program], check=True, timeout=15)


class PermissionPersistence(EngineCase):
    def start(self, fixture="simulation/Simulation.app"):
        path = str(ROOT / "build/fixtures" / fixture)
        build = self.client.manage("inspect", args={"path": path})["build"]
        self.source = dict(path=path, build=build, offline=True, language="en-US")
        args = dict(self.source, name=secrets.token_hex(5))
        target = self.client.manage("launch", args=args, ticket=self.client.reserve())
        return self.ready(self.track(target))

    def ready(self, run):
        run.ready()
        self.assertIs(run.call("hello")["offline"], True)
        return run

    def stop(self, run):
        run.disconnect()
        run.manage("stop")
        status = self.client.wait(run.target, lambda s: s["stage"] == "exited")
        self.assertEqual((status["cleanup"], status["storage"]), ("complete", "retained"))
        until(run.observer.gone)
        return run

    def relaunch(self, stopped, ticket=None):
        target = stopped.manage("relaunch", args=self.source, ticket=ticket or self.client.reserve())
        self.runs.remove(stopped)
        fresh = self.track(target)
        self.assertEqual(fresh.target["instance"], stopped.target["instance"])
        self.assertNotEqual(fresh.target["generation"], stopped.target["generation"])
        return fresh

    def restart(self, run):
        return self.ready(self.relaunch(self.stop(run)))

    def choose(self, run, name, value):
        args = dict(name=name, value=value)
        self.assertIs(run.call("permission", args, self.client.reserve())["dispatched"], True)

    def observe(self, run, location, camera="undetermined"):
        report = run.call("permissions")
        self.assertEqual(report["states"]["location"], location)
        self.assertEqual(report["states"]["camera"], camera)
        self.assertEqual(report["waiting"], [])
        # Supply a fresh fix in every generation. The stored choice determines
        # whether the app sees the original coordinates, a region or no fix.
        fix = dict(lat=12.3456, lon=-56.7891)
        self.assertTrue(run.call("location", fix, self.client.reserve())["dispatched"])
        self.assertTrue(run.tap("read")["dispatched"])
        tree = run.call("tree")
        coordinates = {"granted_approximate": "12.3500 -56.8000", "granted": "12.3456 -56.7891",
                       "once": "12.3456 -56.7891", "denied": "Unavailable", "undetermined": "Unavailable"}
        self.assertEqual(node(tree, "coordinates")["label"], coordinates[location])
        self.assertEqual(node(tree, "camera")["label"], {"undetermined": "0", "denied": "2",
                                                        "granted": "3"}[camera])

    def test_once_replaces_the_saved_approximate_grant(self):
        run = self.start()
        self.choose(run, "camera", "granted")
        self.choose(run, "location", "granted_approximate")
        self.observe(run, "granted_approximate", "granted")
        run = self.restart(run)
        self.observe(run, "granted_approximate", "granted")
        self.choose(run, "location", "once")
        self.observe(run, "once", "granted")
        run = self.restart(run)
        self.observe(run, "undetermined", "granted")

    def test_wildcard_answers_only_new_requests_in_this_generation(self):
        for answer, label, camera in (("denied", "Denied", "granted"),
                                      ("granted", "While in use", "denied")):
            with self.subTest(answer=answer):
                run = self.start("permission-return/Counter.app")
                self.choose(run, "camera", camera)
                before = run.call("permissions")["states"]
                self.assertEqual(before["camera"], camera)
                self.assertEqual(before["location"], "undetermined")
                self.choose(run, "*", answer)
                report = run.call("permissions")
                self.assertEqual(report["next"], answer)
                self.assertEqual(report["states"], before)
                self.assertTrue(run.tap("request")["dispatched"])
                until(lambda: node(run.call("tree"), "callback")["label"] == label)
                self.assertEqual(node(run.call("tree"), "visible")["label"], label)
                decided = dict(before, location=answer)
                report = run.call("permissions")
                self.assertEqual(report["states"], decided)
                self.assertEqual(report["waiting"], [])

                # The answered request is a decision. The default for future
                # requests expires, so a new undecided request needs a prompt.
                run = self.restart(run)
                report = run.call("permissions")
                self.assertEqual(report["next"], "undetermined")
                self.assertEqual(report["states"], decided)
                self.choose(run, "location", "undetermined")
                self.assertTrue(run.tap("request")["dispatched"])
                until(lambda: run.call("permissions")["waiting"] == ["location"])
                self.choose(run, "location", "denied")
                until(lambda: not run.call("permissions")["waiting"])
                self.stop(run)

    def test_wildcard_reset_clears_decisions_default_and_accuracy(self):
        run = self.start()
        pristine = run.call("permissions")["states"]
        self.assertEqual(set(pristine.values()), {"undetermined"})
        for name, value in (("camera", "denied"), ("location", "granted_approximate"),
                            ("photos", "limited"), ("notifications", "provisional"), ("*", "granted")):
            self.choose(run, name, value)
        self.observe(run, "granted_approximate", "denied")
        self.choose(run, "*", "undetermined")
        for generation in range(2):
            if generation:
                run = self.restart(run)
            report = run.call("permissions")
            self.assertEqual(report["states"], pristine)
            self.assertEqual(report["next"], "undetermined")
            self.observe(run, "undetermined")
        self.choose(run, "location", "granted")
        self.observe(run, "granted")

    def test_only_an_explicit_clone_inherits_precision_and_can_revoke_it_independently(self):
        source = self.start()
        self.choose(source, "location", "granted_approximate")
        self.choose(source, "camera", "granted")
        self.stop(source)

        def clone(**options):
            args = dict(name=secrets.token_hex(5), include_data=True, **options)
            copy = self.track(source.manage("clone", args=args, ticket=self.client.reserve()))
            self.assertNotEqual(copy.target["instance"], source.target["instance"])
            return self.ready(self.relaunch(copy))

        plain = clone()
        copied = clone(include_permissions=True)
        self.observe(plain, "undetermined")
        self.observe(copied, "granted_approximate", "granted")
        self.choose(copied, "location", "denied")
        self.choose(copied, "camera", "denied")
        copied = self.restart(copied)
        # Reopen the original after saving the revocation in the copy. A live
        # cached decision would not detect an accidental shared backing file.
        source = self.ready(self.relaunch(source))
        self.observe(copied, "denied", "denied")
        self.observe(source, "granted_approximate", "granted")
        self.observe(plain, "undetermined")

    def write_stopped_state(self, run, data):
        status = run.manage("status")
        self.assertEqual((status["stage"], status["storage"]), ("exited", "retained"))
        self.assertTrue(run.observer.gone())
        path = self.root / "instances" / run.target["instance"] / "state/permissions.json"
        self.assertEqual(path.resolve(), self.root.resolve() / path.relative_to(self.root))
        if path.exists():
            self.assertEqual(path.stat().st_nlink, 1)
        path.write_bytes(data)

    def test_changed_manifest_blocks_the_driver_without_changing_live_state(self):
        run = self.start()
        self.choose(run, "camera", "denied")
        path = self.root / "instances" / run.target["instance"] / "state/permissions.json"
        self.assertEqual(path.resolve(), self.root.resolve() / path.relative_to(self.root))
        self.assertEqual(path.stat().st_nlink, 1)
        previous = path.read_bytes()
        sentinel = b'{"camera":"granted"}'
        path.write_bytes(sentinel)
        for value in ("denied", "granted"):
            ticket = self.client.reserve()
            with self.assertRaisesRegex(EngineError, "^storage_failed$"):
                run.call("permission", {"name": "camera", "value": value}, ticket)
            self.assertEqual(self.client.manage("operation", ticket=ticket)["state"], "rejected")
            self.assertEqual(path.read_bytes(), sentinel)
            self.assertEqual(run.call("permissions")["states"]["camera"], "denied")
        path.write_bytes(previous)
        self.choose(run, "camera", "granted")
        self.assertEqual(run.call("permissions")["states"]["camera"], "granted")

    def test_legacy_permission_dictionary_preserves_accuracy(self):
        run = self.stop(self.start())
        legacy = {"camera": "granted", "location": "granted", "location-accuracy": "approximate"}
        self.write_stopped_state(run, json.dumps(legacy).encode())
        run = self.ready(self.relaunch(run))
        self.observe(run, "granted_approximate", "granted")
        self.choose(run, "camera", "denied")
        self.observe(self.restart(run), "granted_approximate", "denied")

    def test_malformed_permissions_exit_before_control_without_replay(self):
        sibling = self.start()
        self.choose(sibling, "camera", "denied")
        stopped = self.stop(self.start())
        for data in (b'{"camera":"granted","location":', b'{"camera":"granted","location":true}'):
            with self.subTest(data=data):
                self.write_stopped_state(stopped, data)
                ticket = self.client.reserve()
                failed = self.relaunch(stopped, ticket)
                status = self.client.wait(failed.target, lambda s: s["stage"] == "exited"
                                          or s["interactive_ms"] is not None)
                self.assertIsNone(status["interactive_ms"])
                self.assertIs(status["offline"], True)
                report = status["exit"].copy()
                observed = report.pop("observation", None)
                self.assertEqual(report, {"code": 77, "signal": None, "forced": False})
                if observed is not None:
                    self.assertEqual(observed, {"exec_observed": True, "termination_requested": False})
                self.assertEqual(status["exit_kind"], "nonzero")
                self.assertEqual(status["last_stage"], "starting")
                self.assertEqual(status["cleanup"], "complete")
                until(failed.observer.gone)
                with self.assertRaisesRegex(EngineError, "^not_ready$"):
                    failed.call("permissions")
                failed.disconnect()

                # Admission succeeded. A duplicate must return that receipt
                # without starting a second process or granting live access.
                child = failed.observer.record()["child"]
                self.assertIsNotNone(child)
                receipt = self.client.manage("operation", ticket=ticket)
                self.assertEqual(receipt["state"], "complete")
                self.assertEqual(receipt["result"]["value"], failed.target)
                self.assertEqual(stopped.manage("relaunch", args=self.source, ticket=ticket), receipt)
                self.assertEqual(failed.observer.record()["child"], child)
                self.assertTrue(failed.observer.gone())
                self.observe(sibling, "undetermined", "denied")
                stopped = failed


if __name__ == "__main__":
    unittest.main(verbosity=2)

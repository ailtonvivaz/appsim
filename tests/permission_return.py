"""Read a simulated permission again on activation, without opening host settings."""

import unittest

from lifecycle import EngineCase, center, node, until


class PermissionReturn(EngineCase):
    def app_state(self, run, value):
        reply = run.call("app_state", {"value": value}, self.client.reserve())
        self.assertTrue(reply["dispatched"])
        self.assertEqual(run.call("lifecycle")["state"], value)

    def check(self, run, permission, visible, callback, returns):
        current = run.call("permissions")
        self.assertEqual(current["waiting"], [])
        self.assertEqual(current["states"]["location"], permission)
        tree = run.call("tree")
        labels = [node(tree, key)["label"] for key in ("visible", "callback", "returns")]
        self.assertEqual(labels, [visible, callback, str(returns)])

    def deny_prompt(self, run):
        self.assertTrue(run.tap("request")["dispatched"])
        until(lambda: run.call("permissions")["waiting"] == ["location"])
        target = {}

        def ready():
            tree = run.call("tree")
            matches = [n for n in tree["nodes"] if n["role"] == "button"
                       and n.get("label") == "Don’t Allow" and not n.get("covered") and n["frame"][3]]
            if len(matches) != 1:
                return False
            x, y = center(matches[0])
            target.update(x=x, y=y, revision=tree["geometry"]["revision"])
            return True

        until(ready)
        self.assertTrue(run.call("touch", target, self.client.reserve())["dispatched"])
        until(lambda: not run.call("permissions")["waiting"])
        until(lambda: node(run.call("tree"), "callback")["label"] == "Denied")
        self.check(run, "denied", "Denied", "Denied", 0)

    def initial(self, run):
        self.assertTrue(run.call("hello")["offline"])
        self.assertEqual(run.call("lifecycle")["state"], "foreground")
        until(lambda: node(run.call("tree"), "callback")["label"] == "Undetermined")
        self.check(run, "undetermined", "Undetermined", "Undetermined", 0)

    def callback_counts(self, run):
        # Prompt completion can enqueue another callback after the command
        # returns. A second delivery changes the count even for the same state.
        self.assertTrue(run.call("settle", {"quiet_ms": 250})["stable"])
        counts = node(run.call("tree"), "callbacks")["label"]
        requester, observer = map(int, counts.split())
        return requester, observer

    def start_counting(self):
        args = dict(self.inspect("permission-return"), offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.initial(run)
        # Delegate attachment has its own initial notification.
        baseline = self.callback_counts(run)
        self.assertTrue(all(baseline), baseline)
        return run, baseline

    def change(self, run, value, name="location"):
        args = {"name": name, "value": value}
        self.assertTrue(run.call("permission", args, self.client.reserve())["dispatched"])
        until(lambda: not run.call("permissions")["waiting"])

    def test_prompt_tap_notifies_each_manager_once(self):
        run, baseline = self.start_counting()
        self.deny_prompt(run)
        self.assertEqual(self.callback_counts(run), tuple(count + 1 for count in baseline))

    def test_permission_answer_notifies_each_manager_once(self):
        for value, label in (("denied", "Denied"), ("granted", "While in use")):
            with self.subTest(answer=value):
                run, baseline = self.start_counting()
                self.assertTrue(run.tap("request")["dispatched"])
                until(lambda: run.call("permissions")["waiting"] == ["location"])
                self.change(run, value)
                expected = tuple(count + 1 for count in baseline)
                self.assertEqual(self.callback_counts(run), expected)
                self.check(run, value, label, label, 0)
                # A fresh ticket with the same value is not another transition.
                self.change(run, value)
                self.assertEqual(self.callback_counts(run), expected)

    def test_precision_change_and_wildcard_reset_notify_each_manager_once(self):
        run, baseline = self.start_counting()
        self.change(run, "granted")
        self.assertEqual(self.callback_counts(run), tuple(count + 1 for count in baseline))
        self.change(run, "granted_approximate")
        self.assertEqual(self.callback_counts(run), tuple(count + 2 for count in baseline))
        self.check(run, "granted_approximate", "While in use", "While in use", 0)
        self.change(run, "undetermined", name="*")
        self.assertEqual(self.callback_counts(run), tuple(count + 3 for count in baseline))
        self.check(run, "undetermined", "Undetermined", "Undetermined", 0)

    def test_denial_then_temporary_grant_on_return_and_relaunch(self):
        args = dict(self.inspect("permission-return"), offline=True, language="en-US")
        run = self.track(self.client.manage("launch", args=args, ticket=self.client.reserve())).ready()
        self.initial(run)
        self.deny_prompt(run)

        # Drive both transitions locally. No URL or host settings request.
        self.app_state(run, "background")
        grant = {"name": "location", "value": "once"}
        self.assertTrue(run.call("permission", grant, self.client.reserve())["dispatched"])
        self.assertEqual(run.call("permissions")["states"]["location"], "once")
        self.assertEqual([n["id"] for n in run.call("tree")["nodes"]], ["appsim.home.app"])
        self.app_state(run, "foreground")
        self.check(run, "once", "While in use", "While in use", 1)

        run.disconnect()
        run.manage("stop")
        self.client.wait(run.target, lambda s: s["stage"] == "exited" and s["cleanup"] == "complete")
        until(run.observer.gone)
        source = {key: args[key] for key in ("path", "build")}
        target = run.manage("relaunch", args=source, ticket=self.client.reserve())
        self.runs.remove(run)
        fresh = self.track(target).ready()
        self.assertEqual(fresh.target["instance"], run.target["instance"])
        self.assertNotEqual(fresh.target["generation"], run.target["generation"])
        self.initial(fresh)
        self.deny_prompt(fresh)


if __name__ == "__main__":
    unittest.main(verbosity=2)

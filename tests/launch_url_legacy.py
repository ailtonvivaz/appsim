"""Opt-in qualification of hosts supporting the pre-scene app lifecycle.

UIKit can terminate a recent-SDK app without a scene manifest before any
window exists. Check that baseline independently of initial URL delivery.
"""

import unittest

from launch_url import LaunchURLCase


class LegacyLaunchURL(LaunchURLCase):
    def test_delegate_without_url(self):
        run, _, _ = self.start("delegate")
        self.observe(run)


if __name__ == "__main__":
    unittest.main()

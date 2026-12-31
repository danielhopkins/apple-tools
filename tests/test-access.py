#!/usr/bin/env python3
"""Which copy of a tool bin/apple runs, and what stopping a tool does.

Offline. The tools are stubs, and the program that disclaims is a stub around
the real Disclaim.swift. It asks macOS for no permission and reads no user data.

    /usr/bin/python3 tests/test-access.py
"""
import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OWN_GRANT = {"reminders": "reminders", "calendar": "apple-calendar",
             "contacts": "apple-contacts"}
OTHERS = {"notes": "apple-notes", "mail": "apple-mail", "maps": "apple-maps",
          "messages": "apple-messages", "phone": "apple-phone"}


class WhichCopy(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name
        self.brew = os.path.join(self.root, "brew", "bin")
        self.app = os.path.join(self.root, "app")
        os.makedirs(self.brew)
        os.makedirs(self.app)
        shutil.copy(os.path.join(ROOT, "bin", "apple"), self.brew)
        for name in [*OWN_GRANT.values(), *OTHERS.values()]:
            self.stub(self.brew, name)
            self.stub(self.app, name)

    def stub(self, folder, name):
        path = os.path.join(folder, name)
        with open(path, "w") as f:
            f.write('#!/bin/sh\necho "%s $*"\nexit 77\n' % os.path.basename(folder))
        os.chmod(path, 0o755)

    def run_apple(self, tool, apple=None, **env):
        env = {"APPLE_TOOLS_APP_HELPERS": self.app, "APPLE_TOOLS_PROXY": "never", **env}
        base = {k: v for k, v in os.environ.items() if not k.startswith("APPLE_TOOLS_")}
        r = subprocess.run([apple or os.path.join(self.brew, "apple"), tool, "a b", "c"],
                           env={**base, **env}, capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 77, r.stderr)
        return r.stdout.strip()

    def test_the_app_copy_runs_only_the_three(self):
        for tool in OWN_GRANT:
            self.assertEqual(self.run_apple(tool), "app a b c", tool)
        for tool in OTHERS:
            self.assertEqual(self.run_apple(tool), "bin a b c", tool)

    def test_without_the_app_homebrew_runs(self):
        for missing in ("/nonexistent", ""):
            for tool in OWN_GRANT:
                self.assertEqual(
                    self.run_apple(tool, APPLE_TOOLS_APP_HELPERS=missing), "bin a b c")

    def test_one_missing_copy_does_not_take_the_others(self):
        os.unlink(os.path.join(self.app, "reminders"))
        self.assertEqual(self.run_apple("reminders"), "bin a b c")
        self.assertEqual(self.run_apple("calendar"), "app a b c")

    def test_request_access_skips_the_proxy(self):
        self.stub(self.root, "proxy")
        env = {**os.environ, "APPLE_TOOLS_APP_HELPERS": self.app,
               "APPLE_TOOLS_PROXY": "always",
               "APPLE_TOOLS_PROXY_CLIENT": os.path.join(self.root, "proxy")}
        env.pop("APPLE_TOOLS_BIN", None)
        for command, copy in (("request-access", "app"),
                              ("status", os.path.basename(self.root))):
            r = subprocess.run([os.path.join(self.brew, "apple"), "contacts", command],
                               env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r.stdout.split()[0], copy, command)

    def test_an_override_still_wins(self):
        dev = os.path.join(self.root, "dev")
        os.mkdir(dev)
        self.stub(dev, "reminders")
        self.assertEqual(self.run_apple("reminders", APPLE_TOOLS_BIN=dev), "dev a b c")

    def test_an_app_bundle_runs_its_own_copy(self):
        bundle = os.path.join(self.root, "Dev.app", "Contents", "Helpers")
        os.makedirs(bundle)
        apple = shutil.copy(os.path.join(ROOT, "bin", "apple"), bundle)
        self.stub(bundle, "reminders")
        self.assertEqual(self.run_apple("reminders", apple=apple), "Helpers a b c")

    def test_a_checkout_runs_its_own_build(self):
        checkout = os.path.join(self.root, "checkout")
        build = os.path.join(checkout, "swift", ".build", "release")
        os.makedirs(os.path.join(checkout, "bin"))
        os.makedirs(build)
        apple = shutil.copy(os.path.join(ROOT, "bin", "apple"),
                            os.path.join(checkout, "bin"))
        self.stub(build, "reminders")
        self.assertEqual(self.run_apple("reminders", apple=apple), "release a b c")


STOPS = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT)
STUB = r"""
import Darwin
import Foundation
typealias Responsible = @convention(c) (pid_t) -> pid_t
TCCResponsibility.claimOwnIdentity(unless: false)
let find = unsafeBitCast(
    dlsym(UnsafeMutableRawPointer(bitPattern: -2),
          "responsibility_get_pid_responsible_for_pid"), to: Responsible.self)
print(getpid(), getppid(), find(getpid()))
fflush(stdout)
if let code = CommandLine.arguments.dropFirst().first { exit(Int32(code)!) }
sleep(60)
"""


class Stopping(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        main = os.path.join(tmp.name, "main.swift")
        with open(main, "w") as f:
            f.write(STUB)
        cls.tool = os.path.join(tmp.name, "tool")
        source = os.environ.get("DISCLAIM_SOURCE") or os.path.join(
            ROOT, "swift", "Sources", "TCCResponsibility", "Disclaim.swift")
        subprocess.run(["swiftc", "-swift-version", "5", "-o", cls.tool, main, source],
                       check=True)

    def start(self, *arguments, ignore=()):
        def signals():
            # A shell starts a background job with SIGINT and SIGQUIT ignored.
            for number in STOPS:
                signal.signal(number, signal.SIG_IGN if number in ignore
                              else signal.SIG_DFL)

        p = subprocess.Popen([self.tool, *arguments], stdout=subprocess.PIPE,
                             text=True, preexec_fn=signals)
        self.addCleanup(p.stdout.close)
        child, parent, responsible = map(int, p.stdout.readline().split())
        self.assertEqual(parent, p.pid)
        self.assertEqual(responsible, child, "the child is not its own responsible process")
        self.addCleanup(self.kill, child)
        return p, child

    @staticmethod
    def kill(pid):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

    def assert_gone(self, pid):
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(0.02)
        self.fail("the child still runs")

    def test_the_exit_code_passes_through(self):
        p, _ = self.start("77")
        self.assertEqual(p.wait(10), 77)

    def test_a_signal_stops_the_child_too(self):
        for number in STOPS:
            with self.subTest(number):
                p, child = self.start()
                p.send_signal(number)
                self.assertEqual(p.wait(10), -number)
                self.assert_gone(child)

    def test_an_ignored_signal_stays_ignored(self):
        p, child = self.start(ignore=[signal.SIGHUP])
        p.send_signal(signal.SIGHUP)
        time.sleep(0.3)
        self.assertIsNone(p.poll())
        os.kill(child, 0)
        p.terminate()
        self.assertEqual(p.wait(10), -signal.SIGTERM)


if __name__ == "__main__":
    unittest.main()

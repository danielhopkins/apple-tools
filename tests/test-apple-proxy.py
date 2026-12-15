#!/usr/bin/env python3
"""bin/apple and the AppleTools proxy, offline, with stub binaries.

Exit 250 from the proxy means the app did not run the command, so bin/apple
must run the real tool. Any other status belongs to the tool, and bin/apple
exits with it. The real client is compiled and given a fake app on a socket in
a temporary home. Nothing here talks to the app or reads any user data.

    /usr/bin/python3 tests/test-apple-proxy.py
"""
import glob
import os
import socket
import subprocess
import tempfile
import threading
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APPLE = os.path.join(ROOT, "bin", "apple")


def stub(path, body):
    with open(path, "w") as f:
        f.write("#!/bin/sh\n" + body + "\n")
    os.chmod(path, 0o755)


class ProxyStatus(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.bin = os.path.join(self.tmp.name, "bin")
        os.mkdir(self.bin)
        stub(os.path.join(self.bin, "reminders"), 'echo "tool $*"')

    def tearDown(self):
        self.tmp.cleanup()

    def apple(self, proxy_body):
        proxy = os.path.join(self.tmp.name, "apple-proxy")
        stub(proxy, proxy_body)
        env = dict(
            os.environ,
            APPLE_TOOLS_BIN=self.bin,
            APPLE_TOOLS_PROXY="always",
            APPLE_TOOLS_PROXY_CLIENT=proxy,
        )
        return subprocess.run(
            [APPLE, "reminders", "show-lists"],
            env=env, capture_output=True, text=True, timeout=30,
        )

    def test_250_runs_the_tool(self):
        r = self.apple('echo "proxy $*"; exit 250')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "proxy reminders show-lists\ntool show-lists\n")

    def test_other_status_is_kept(self):
        r = self.apple('echo "proxy $*"; exit 3')
        self.assertEqual(r.returncode, 3, r.stderr)
        self.assertEqual(r.stdout, "proxy reminders show-lists\n")

    def test_success_does_not_run_the_tool(self):
        r = self.apple('echo "proxy $*"')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "proxy reminders show-lists\n")


class ClientStatus(unittest.TestCase):
    """The real apple-proxy client against a fake app."""

    @classmethod
    def setUpClass(cls):
        # /tmp, because a socket path over 103 bytes does not fit sockaddr_un.
        cls.tmp = tempfile.TemporaryDirectory(dir="/tmp")
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.client = os.path.join(cls.tmp.name, "apple-proxy")
        subprocess.run(
            ["swiftc", "-swift-version", "5", "-o", cls.client,
             os.path.join(ROOT, "app", "Sources", "PeerIdentity.swift")]
            + glob.glob(os.path.join(ROOT, "app", "ProxyClient", "*.swift")),
            check=True)
        support = os.path.join(
            cls.tmp.name, "Library", "Application Support", "apple-tools")
        os.makedirs(support)
        cls.socket = os.path.join(support, "tools.sock")

    def ask(self, answer):
        """Run the client once. The fake app reads the request, then sends
        `answer` and closes."""
        requests = []
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(self.socket)
            self.addCleanup(os.unlink, self.socket)
            server.listen(1)
            server.settimeout(30)

            def serve():
                peer, _ = server.accept()
                with peer:
                    requests.append(peer.makefile("rb").readline())
                    peer.sendall(answer)

            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            r = subprocess.run(
                [self.client, "reminders", "show-lists"],
                env=dict(os.environ, CFFIXED_USER_HOME=self.tmp.name),
                capture_output=True, text=True, timeout=30)
            thread.join(30)
        self.assertEqual(len(requests), 1, "the client never reached the fake app")
        return r

    def test_lost_reply_is_not_250(self):
        # The app may have run the command. 250 would run it a second time.
        r = self.ask(b"")
        self.assertEqual(r.returncode, 74, r.stderr)
        self.assertIn("may have run", r.stderr)

    def test_refusal_is_250(self):
        r = self.ask(b'{"ok": false, "error": "refused"}\n')
        self.assertEqual(r.returncode, 250, r.stderr)

    def test_reply_is_passed_through(self):
        r = self.ask(b'{"ok": true, "status": 3, "stdout": "o", "stderr": "e"}\n')
        self.assertEqual((r.returncode, r.stdout, r.stderr), (3, "o", "e"))


if __name__ == "__main__":
    unittest.main(verbosity=2)

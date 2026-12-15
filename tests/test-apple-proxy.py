#!/usr/bin/env python3
"""bin/apple and the AppleTools proxy, offline, with stub binaries.

Exit 250 from the proxy means the app did not run the command, so bin/apple
must run the real tool. Any other status belongs to the tool, and bin/apple
exits with it. The real client is compiled and given a fake app on a socket in
a temporary home, then the real daemon, with a stub dispatcher and a stub
signature check. Nothing here talks to the app or reads any user data.

    /usr/bin/python3 tests/test-apple-proxy.py
"""
import glob
import hashlib
import json
import os
import pty
import signal
import socket
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APPLE = os.path.join(ROOT, "bin", "apple")


def stub(path, body):
    with open(path, "w") as f:
        f.write("#!/bin/sh\n" + body + "\n")
    os.chmod(path, 0o755)


def swiftc(output, *sources):
    subprocess.run(["swiftc", "-swift-version", "5", "-o", output, *sources],
                   check=True)


def wait_for(what, condition):
    deadline = time.time() + 20
    while not condition():
        if time.time() > deadline:
            raise AssertionError("timed out waiting for " + what)
        time.sleep(0.02)


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except FileNotFoundError:
        return ""


CLIENT_SOURCES = glob.glob(os.path.join(ROOT, "app", "ProxyClient", "*.swift"))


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
        swiftc(cls.client, os.path.join(ROOT, "app", "Sources", "PeerIdentity.swift"),
               *CLIENT_SOURCES)
        support = os.path.join(
            cls.tmp.name, "Library", "Application Support", "apple-tools")
        os.makedirs(support)
        cls.socket = os.path.join(support, "tools.sock")

    def ask(self, answer, command=None, **env):
        """Run the client once. The fake app reads the request, then sends
        `answer` and closes. The caller's stdin holds "body"."""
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
                [command or self.client, "reminders", "show-lists"],
                env=dict(os.environ, CFFIXED_USER_HOME=self.tmp.name, **env),
                input="body", capture_output=True, text=True, timeout=30)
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

    def test_older_app_runs_nothing_and_the_tool_gets_the_input(self):
        # The exact refusal of the app before "run-here". It ignores the keys it
        # does not know, so the op itself has to be one it refuses.
        bin_dir = os.path.join(self.tmp.name, "bin")
        os.mkdir(bin_dir)
        stub(os.path.join(bin_dir, "reminders"), 'echo "tool $*: $(cat)"')
        r = self.ask(
            b'{"ok": false, "error": "expected {op:\\"run\\", args:[\xe2\x80\xa6]}"}\n',
            command=APPLE, APPLE_TOOLS_BIN=bin_dir, APPLE_TOOLS_PROXY="always",
            APPLE_TOOLS_PROXY_CLIENT=self.client)
        self.assertEqual((r.returncode, r.stdout), (0, "tool show-lists: body\n"))
        self.assertIn("older version", r.stderr)


# The tool behind the daemon. Each run leaves one line in $HOME/ran.
DISPATCHER = r"""
echo "$1" >> "$HOME/ran"
case "$1" in
    sum)     shasum -a 256 | cut -d' ' -f1 ;;
    folder)  pwd -P ;;
    ignore)  echo ignored ;;
    isatty)  if [ -t 0 ]; then echo terminal; else echo "not a terminal"; fi; cat ;;
    wait)    echo $$ > "$HOME/wait.pid"
             while [ ! -e "$HOME/go" ]; do sleep 0.05; done; echo waited ;;
    stubborn) trap '' INT
             touch "$HOME/stubborn.up"
             while [ ! -e "$HOME/go" ]; do sleep 0.05; done
             head -c 3000000 /dev/zero | tr '\0' x ;;
    count)   shift; echo $# "$(printf %s "$1" | wc -c)" ;;
esac
"""

# In place of app/Sources/PeerIdentity.swift: a test binary has no Developer ID
# signature, and the real check refuses it.
ANY_PEER = """
enum PeerIdentity {
    struct Peer { let pid: Int32; let valid: Bool; let reason: String }
    static func check(_ client: Int32) -> Peer {
        Peer(pid: 1, valid: true, reason: "test")
    }
}
"""

# app/Sources/Child.swift with nothing around it, to print what a child gets.
PRINT_ENVIRONMENT = """
import Foundation
enum Paths {
    static let helpersDirectory: URL? = nil
    static let notesDirectory: URL? = nil
    static let modelsDirectory: URL? = nil
}
@main enum Main {
    static func main() throws {
        FileHandle.standardOutput.write(
            try JSONSerialization.data(withJSONObject: Child.environment()))
    }
}
"""


class Daemon(unittest.TestCase):
    """The real client and the real daemon, with the app's own environment."""

    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(dir="/tmp")
        cls.addClassCleanup(cls.build.cleanup)
        build = cls.build.name
        for name, source in (("AnyPeer.swift", ANY_PEER),
                             ("PrintEnvironment.swift", PRINT_ENVIRONMENT)):
            with open(os.path.join(build, name), "w") as f:
                f.write(source)
        cls.client = os.path.join(build, "apple-proxy")
        swiftc(cls.client, os.path.join(build, "AnyPeer.swift"), *CLIENT_SOURCES)
        cls.environment = os.path.join(build, "environment")
        swiftc(cls.environment, os.path.join(build, "PrintEnvironment.swift"),
               os.path.join(ROOT, "app", "Sources", "Child.swift"))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = os.path.realpath(tmp.name)
        support = os.path.join(
            self.home, "Library", "Application Support", "apple-tools")
        os.makedirs(support)
        self.socket = os.path.join(support, "tools.sock")
        self.env = dict(os.environ, HOME=self.home, CFFIXED_USER_HOME=self.home)
        # A caller's own setting must not decide what these tests exercise.
        self.env.pop("APPLE_TOOLS_PROXY", None)
        self.dispatcher = os.path.join(self.home, "apple")
        stub(self.dispatcher, DISPATCHER)

    def serve(self, dispatcher=None, **env):
        """Start the daemon the way ToolProxy.start() does."""
        child_env = json.loads(subprocess.check_output(
            [self.environment], env=dict(self.env, **env)))
        log = os.path.join(self.home, "proxy.log")
        self.daemon = subprocess.Popen(
            [self.client, "--serve", self.socket, dispatcher or self.dispatcher, log],
            env=child_env, stdin=subprocess.DEVNULL)

        def stop():
            self.daemon.kill()
            self.daemon.wait()
        self.addCleanup(stop)
        # Lets a tool that still waits end, whatever the test did.
        self.addCleanup(self.touch, "go")
        wait_for("the daemon", lambda: "listening" in read(log))

    def touch(self, name):
        open(os.path.join(self.home, name), "w").close()

    def ran(self):
        return read(os.path.join(self.home, "ran")).split()

    def start(self, *arguments, **options):
        options.setdefault("stdin", subprocess.DEVNULL)
        options.setdefault("cwd", self.home)
        p = subprocess.Popen([self.client, *arguments], env=self.env,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options)
        self.addCleanup(p.stdout.close)
        self.addCleanup(p.stderr.close)
        return p

    def finish(self, p, input=None):
        try:
            out, err = p.communicate(input, timeout=30)
        except subprocess.TimeoutExpired:
            p.kill()
            raise
        return p.returncode, out.decode(), err.decode()

    def ask_raw(self, request, fds=()):
        """Speak the protocol directly, as a client of another version does."""
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(30)
            s.connect(self.socket)
            socket.send_fds(s, [request], list(fds))
            if not request.endswith(b"\n"):
                s.shutdown(socket.SHUT_WR)
            return s.makefile("rb").readline()

    # The app without Full Disk Access.

    def test_a_child_of_the_app_does_not_call_the_proxy(self):
        mail = os.path.join(self.home, "Library", "Mail")
        os.mkdir(mail, 0)
        self.addCleanup(os.chmod, mail, 0o700)
        bin_dir = os.path.join(self.home, "bin")
        os.mkdir(bin_dir)
        stub(os.path.join(bin_dir, "reminders"), 'echo "tool $*"')
        # Counts the calls, and ends a loop at 5.
        counted = os.path.join(self.home, "counted-proxy")
        stub(counted, 'echo call >> "$HOME/calls"\n'
                      '[ "$(wc -l < "$HOME/calls")" -ge 5 ] && exit 250\n'
                      'exec "%s" "$@"' % self.client)
        self.env.update(APPLE_TOOLS_BIN=bin_dir, APPLE_TOOLS_PROXY_CLIENT=counted)
        self.serve(dispatcher=APPLE)
        r = subprocess.run([APPLE, "reminders", "show-lists"], env=self.env,
                           stdin=subprocess.DEVNULL, capture_output=True,
                           text=True, timeout=60)
        self.assertEqual((r.returncode, r.stdout), (0, "tool show-lists\n"), r.stderr)
        self.assertEqual(read(os.path.join(self.home, "calls")).split(), ["call"])

    # A caller that leaves.

    def test_ctrl_c_keeps_the_other_replies(self):
        self.serve()
        other = self.start("stubborn")
        wait_for("the other tool",
                 lambda: os.path.exists(os.path.join(self.home, "stubborn.up")))
        # One caller whose tool stops with it, and one whose tool does not and
        # so writes a large reply to a closed socket.
        leaves = self.start("wait")
        wait_for("the tool", lambda: read(os.path.join(self.home, "wait.pid")))
        leaves_late = self.start("stubborn")
        wait_for("the third tool", lambda: len(self.ran()) == 3)
        for p in (leaves, leaves_late):
            p.send_signal(signal.SIGINT)
            p.wait(30)
        log = os.path.join(self.home, "proxy.log")
        wait_for("the first lost reply", lambda: read(log).count("left before") == 1)
        self.touch("go")
        wait_for("the second lost reply", lambda: read(log).count("left before") == 2)
        status, out, err = self.finish(other)
        self.assertEqual((status, len(out), err), (0, 3000000, ""))
        self.assertIsNone(self.daemon.poll(), "the daemon died")
        self.assertEqual(self.finish(self.start("ignore")), (0, "ignored\n", ""))

    def test_ctrl_c_stops_the_tool(self):
        self.serve()
        p = self.start("wait")
        wait_for("the tool", lambda: read(os.path.join(self.home, "wait.pid")).strip())
        pid = int(read(os.path.join(self.home, "wait.pid")))
        p.send_signal(signal.SIGINT)
        p.wait(30)

        def gone():
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
        wait_for("the tool to stop", gone)

    # The caller's stdin.

    def test_large_binary_input_arrives_whole(self):
        self.serve()
        body = bytes(range(256)) * 40000 + b"\xff\x00\n"
        want = hashlib.sha256(body).hexdigest() + "\n"
        pipe = self.start("sum", stdin=subprocess.PIPE)
        self.assertEqual(self.finish(pipe, body), (0, want, ""))
        path = os.path.join(self.home, "body")
        with open(path, "wb") as f:
            f.write(body)
        with open(path, "rb") as f:
            self.assertEqual(self.finish(self.start("sum", stdin=f)), (0, want, ""))

    def test_no_stdin_is_empty(self):
        self.serve()
        want = hashlib.sha256(b"").hexdigest() + "\n"
        self.assertEqual(self.finish(self.start("sum")), (0, want, ""))
        closed = subprocess.run(["/bin/sh", "-c", 'exec "$0" sum <&-', self.client],
                                env=self.env, cwd=self.home, capture_output=True,
                                text=True, timeout=30)
        self.assertEqual((closed.returncode, closed.stdout, closed.stderr), (0, want, ""))

    def test_a_terminal_is_empty_and_is_not_a_terminal(self):
        # The tool's output comes at the end, so a tool that asked a question
        # on this terminal would wait for ever.
        self.serve()
        ours, theirs = pty.openpty()
        self.addCleanup(os.close, ours)
        self.addCleanup(os.close, theirs)
        self.assertEqual(self.finish(self.start("isatty", stdin=theirs)),
                         (0, "not a terminal\n", ""))

    def test_an_open_pipe_does_not_hold_a_tool_that_reads_nothing(self):
        self.serve()
        ours, theirs = os.pipe()
        self.addCleanup(os.close, ours)
        self.addCleanup(os.close, theirs)
        self.assertEqual(self.finish(self.start("ignore", stdin=ours)),
                         (0, "ignored\n", ""))

    def test_unread_input_stays_with_the_caller(self):
        self.serve()
        r = subprocess.run(
            ["/bin/sh", "-c", 'while read -r x; do echo "$x"; "$0" ignore; done',
             self.client],
            env=self.env, cwd=self.home, input="a\nb\n", capture_output=True,
            text=True, timeout=30)
        self.assertEqual(r.stdout, "a\nignored\nb\nignored\n", r.stderr)

    # The caller's folder.

    def test_the_tool_runs_in_the_callers_folder(self):
        self.serve()
        folder = os.path.join(self.home, "a folder é")
        os.mkdir(folder)
        self.assertEqual(self.finish(self.start("folder", cwd=folder)),
                         (0, folder + "\n", ""))

    def run_after(self, change):
        """`change` the folder the caller is already in, then run the client."""
        folder = os.path.join(self.home, "gone")
        os.mkdir(folder)
        r = subprocess.run(
            ["/bin/sh", "-c", 'cd "$1" && %s "$1" && exec "$0" folder' % change,
             self.client, folder],
            env=self.env, cwd=self.home, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=30)
        if os.path.exists(folder):
            os.chmod(folder, 0o700)
        return r

    def test_a_folder_that_is_gone_or_closed_runs_nothing(self):
        self.serve()
        for change in ("rmdir", "chmod 000"):
            with self.subTest(change):
                r = self.run_after(change)
                self.assertEqual((r.returncode, r.stdout), (250, ""), r.stderr)
                self.assertIn("did not run the command", r.stderr)
                self.assertIn("folder", r.stderr)
        # Gone between the client's look and the daemon's.
        with open(os.devnull, "rb") as null:
            answer = json.loads(self.ask_raw(
                b'{"op": "run-here", "args": ["folder"], "cwd": "/no/such/folder"}\n',
                [null.fileno()]))
        self.assertFalse(answer["ok"])
        self.assertIn("/no/such/folder", answer["error"])
        self.assertEqual(self.ran(), [])

    # Other requests.

    def test_an_older_client_still_works(self):
        self.serve()
        answer = json.loads(self.ask_raw(b'{"op": "run", "args": ["sum"]}\n'))
        self.assertEqual((answer["ok"], answer["status"], answer["stdout"]),
                         (True, 0, hashlib.sha256(b"").hexdigest() + "\n"))
        self.assertEqual(self.ran(), ["sum"])

    def test_a_request_without_its_input_or_its_end_runs_nothing(self):
        self.serve()
        here = b'{"op": "run-here", "args": ["ignore"], "cwd": "/tmp"}'
        self.assertFalse(json.loads(self.ask_raw(here + b"\n"))["ok"])
        with open(os.devnull, "rb") as null:
            self.assertEqual(self.ask_raw(here, [null.fileno()]), b"")
        self.assertEqual(self.ran(), [])

    def test_a_long_command_line(self):
        self.serve()
        self.assertEqual(self.finish(self.start("count", "x" * 500000)),
                         (0, "1   500000\n", ""))


if __name__ == "__main__":
    unittest.main(verbosity=2)

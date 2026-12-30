#!/usr/bin/env python3
"""The app's vault at launch, offline: app/Sources/Vault.swift for real.

Each test has a support folder and a keychain FILE of its own in a temporary
folder, and real encrypted images made by hdiutil in it. The app's `Paths` is
replaced below, and it is the only place that names the real folder and the
real key, so neither can be reached from here. Nothing here runs the app.

    /usr/bin/python3 tests/test-app-vault.py
"""
import json
import os
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = os.path.join(ROOT, "app", "Sources")
INDEX = os.path.join(ROOT, "lab", "index.py")

# In place of app/Sources/Paths.swift.
PATHS = """
import Foundation
import Security

enum Paths {
    static let env = ProcessInfo.processInfo.environment
    static let supportDirectory = URL(fileURLWithPath: env["TEST_SUPPORT"]!)
    static let plainDatabase = supportDirectory.appendingPathComponent("lab-index.db")
    static var database: URL {
        let inVault = Vault.databaseInVault
        return FileManager.default.fileExists(atPath: inVault.path) ? inVault : plainDatabase
    }
    static let indexScript: URL? = URL(fileURLWithPath: env["TEST_SCRIPT"]!)
    static let python = URL(fileURLWithPath: "/usr/bin/python3")
    static let initTimeout = TimeInterval(env["TEST_INIT_TIMEOUT"] ?? "60")!
    static let helpersDirectory: URL? = nil
    static let notesDirectory: URL? = nil
    static let modelsDirectory: URL? = nil

    static let vaultKey: KeychainItem = {
        SecKeychainSetUserInteractionAllowed(false)
        let path = env["TEST_KEYCHAIN"]!
        var file: SecKeychain?
        if FileManager.default.fileExists(atPath: path) {
            precondition(SecKeychainOpen(path, &file) == errSecSuccess)
            if env["TEST_LOCKED"] == nil {
                precondition(SecKeychainUnlock(file, 8, "invented", true) == errSecSuccess)
            } else {
                SecKeychainLock(file)
            }
        } else {
            precondition(SecKeychainCreate(path, 8, "invented", false, nil, &file)
                         == errSecSuccess)
        }
        return KeychainItem(service: "test.invented.vault", account: "test", file: file)
    }()
}
"""

MAIN = """
import Foundation

@main enum Main {
    static func main() throws {
        var answer: [String: Any] = [:]
        switch CommandLine.arguments[1] {
        case "prepare":
            let wait = TimeInterval(Paths.env["TEST_WAIT"] ?? "60")!
            let launch = Vault.prepare(wait: wait) { _ in }
            answer = ["failure": launch.failure ?? "", "usable": launch.usable]
        case "create":
            do { try Vault.create(); answer = ["failure": ""] }
            catch { answer = ["failure": "\\(error)"] }
        case "key":
            answer = ["key": try Paths.vaultKey.read() ?? ""]
        case "add":
            do { try Paths.vaultKey.add(CommandLine.arguments[2]); answer = ["failure": ""] }
            catch { answer = ["failure": "\\(error)"] }
        case "run":
            let result = Child.run(URL(fileURLWithPath: "/bin/sh"),
                                   ["-c", CommandLine.arguments[2]], timeout: 1)
            answer = ["ok": result.ok, "timedOut": result.timedOut]
        default: Vault.unmount()
        }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: answer))
    }
}
"""


class Vault(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = tempfile.TemporaryDirectory()
        cls.addClassCleanup(build.cleanup)
        extra = []
        for name, text in (("Paths.swift", PATHS), ("Main.swift", MAIN)):
            extra.append(os.path.join(build.name, name))
            with open(extra[-1], "w") as f:
                f.write(text)
        cls.tool = os.path.join(build.name, "vault")
        subprocess.run(
            ["swiftc", "-swift-version", "5", "-suppress-warnings", "-o", cls.tool, *extra]
            + [os.path.join(SOURCES, n)
               for n in ("Vault.swift", "KeychainItem.swift", "Child.swift")],
            check=True)

    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.home)
        self.support = self.at("support")
        os.mkdir(self.support, 0o700)
        self.image = self.at("support/index.sparsebundle")
        self.mount = self.at("support/mnt")
        self.plain = self.at("support/lab-index.db")
        self.inside = self.at("support/mnt/lab-index.db")
        self.env = dict(os.environ, HOME=self.home, CFFIXED_USER_HOME=self.home,
                        TEST_SUPPORT=self.support, TEST_SCRIPT=INDEX,
                        TEST_KEYCHAIN=self.at("test.keychain"))
        self.addCleanup(self.quit)

    def at(self, path):
        return os.path.join(self.home, path)

    def start(self, *arguments, **env):
        return subprocess.Popen([self.tool, *arguments], env=dict(self.env, **env),
                                stdout=subprocess.PIPE)

    def finish(self, process):
        out, _ = process.communicate(timeout=60)
        self.assertEqual(process.returncode, 0)
        return json.loads(out)

    def do(self, *arguments, **env):
        return self.finish(self.start(*arguments, **env))

    def quit(self):
        """What the app does at quit. Every launch starts with it detached."""
        if os.path.ismount(self.mount):
            self.do("unmount")
            self.assertFalse(os.path.ismount(self.mount), "the image is still attached")

    def script(self, body):
        path = self.at("index.py")
        with open(path, "w") as f:
            f.write("import os, subprocess, sys, time\n" + body)
        return path

    def records(self, path):
        with sqlite3.connect(path) as db:
            count = db.execute("SELECT COUNT(*) FROM record").fetchone()[0]
        db.close()
        return count

    def make_plain(self, records):
        subprocess.run(["/usr/bin/python3", INDEX, "--db", self.plain, "init"],
                       check=True, stdout=subprocess.DEVNULL)
        with sqlite3.connect(self.plain) as db:
            names = [r[1] for r in db.execute("PRAGMA table_info(record)")
                     if r[3] and r[4] is None and not r[5]]
            for n in range(records):
                db.execute("INSERT INTO record (%s) VALUES (%s)" % (
                    ",".join(names), ",".join("?" * len(names))),
                    ["invented-%d" % n] * len(names))
        db.close()

    def assert_nothing_made(self, answer, said):
        self.assertFalse(answer["usable"])
        self.assertIn(said, answer["failure"])
        self.assertFalse(os.path.lexists(self.plain))

    # A new Mac.

    def test_a_new_mac_gets_an_empty_index_in_the_vault(self):
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertTrue(os.path.ismount(self.mount))
        self.assertEqual(self.records(self.inside), 0)
        self.assertFalse(os.path.lexists(self.plain))
        self.quit()
        self.assertFalse(os.path.exists(self.inside))
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertTrue(os.path.exists(self.inside))

    # 1. An image that cannot be seen, and its key.

    def test_a_link_to_a_missing_drive_is_not_a_new_mac(self):
        os.symlink("/Volumes/no such drive/index.sparsebundle", self.image)
        self.assertEqual(self.do("add", "the key of the real vault")["failure"], "")
        self.assert_nothing_made(self.do("prepare"), "attach failed - No such file")
        self.assertIn("already", self.do("create")["failure"])
        self.assertEqual(self.do("key")["key"], "the key of the real vault")
        self.assertTrue(os.path.islink(self.image))

    def test_the_support_folder_on_a_missing_drive(self):
        os.rmdir(self.support)
        os.symlink("/Volumes/no such drive/support", self.support)
        self.assert_nothing_made(self.do("prepare"), "No such file")
        self.assertEqual(self.do("key")["key"], "")

    def test_a_key_that_exists_is_used_and_never_replaced(self):
        self.do("add", "an older key")
        self.assertIn("-25299", self.do("add", "another key")["failure"])
        self.assertTrue(self.do("prepare")["usable"])
        self.assertEqual(self.do("key")["key"], "an older key")

    def test_a_key_that_cannot_be_read_stops_the_creation(self):
        self.do("add", "an older key")
        self.assert_nothing_made(self.do("prepare", TEST_LOCKED="1"),
                                 "cannot read the vault key")
        self.assertFalse(os.path.lexists(self.image))
        self.assertEqual(self.do("key")["key"], "an older key")

    # 2. A creation that fails.

    def test_a_failed_mount_leaves_no_plaintext_and_is_tried_again(self):
        open(self.mount, "w").close()
        self.assert_nothing_made(self.do("prepare"), "mnt")
        key = self.do("key")["key"]
        self.assertTrue(key)
        os.remove(self.mount)
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(self.records(self.inside), 0)
        self.assertEqual(self.do("key")["key"], key)

    def test_a_failed_init_leaves_no_plaintext_and_is_tried_again(self):
        # It leaves half an index, which must not count as one.
        broken = self.script("open(sys.argv[2], 'w').close(); sys.exit('invented reason')")
        self.assert_nothing_made(self.do("prepare", TEST_SCRIPT=broken), "invented reason")
        self.quit()
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(self.records(self.inside), 0)

    # An index from before the vault stays where it is, byte for byte.

    def assert_plain_is_left_alone(self, image):
        with open(self.plain, "rb") as f:
            before = f.read()
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        with open(self.plain, "rb") as f:
            self.assertEqual(f.read(), before)
        self.assertEqual(self.records(self.plain), 3)
        self.assertFalse(os.path.exists(self.inside))
        self.assertEqual(os.path.exists(self.image), image)

    def test_an_old_plaintext_index_stays_without_a_vault(self):
        self.make_plain(3)
        self.assert_plain_is_left_alone(image=False)
        self.assertEqual(self.do("key")["key"], "")

    def test_an_old_plaintext_index_stays_with_a_key(self):
        self.make_plain(3)
        self.do("add", "an older key")
        self.assert_plain_is_left_alone(image=False)
        self.assertEqual(self.do("key")["key"], "an older key")

    def test_an_old_plaintext_index_stays_beside_an_empty_vault(self):
        self.do("prepare")
        os.remove(self.inside)
        self.quit()
        self.make_plain(3)
        for marker in (False, True):
            with self.subTest(marker=marker):
                if marker:
                    open(self.at("support/index.creating"), "w").close()
                self.assert_plain_is_left_alone(image=True)
                self.quit()

    # 3. A folder that cannot be read.

    def test_an_unreadable_support_folder_is_not_a_new_mac(self):
        os.chmod(self.support, 0)
        self.addCleanup(os.chmod, self.support, 0o700)
        self.assert_nothing_made(self.do("prepare"), "Permission denied")
        self.assertEqual(stat.S_IMODE(os.stat(self.support).st_mode), 0)
        os.chmod(self.support, 0o700)
        self.assertEqual(os.listdir(self.support), [])
        self.assertEqual(self.do("key")["key"], "")

    def test_an_unreadable_vault_is_not_an_empty_one(self):
        self.do("prepare")
        os.chmod(self.mount, 0)
        self.addCleanup(os.chmod, self.mount, 0o700)
        open(self.at("support/index.creating"), "w").close()
        self.assert_nothing_made(self.do("prepare"), "Permission denied")
        os.chmod(self.mount, 0o700)
        self.assertEqual(self.records(self.inside), 0)

    # 4. Two copies of the app.

    def test_two_copies_make_one_index(self):
        slow = self.script("open(%r, 'a').write('init\\n'); time.sleep(1)\n"
                           "sys.exit(subprocess.call([sys.executable, %r] + sys.argv[1:]))"
                           % (self.at("inits"), INDEX))
        copies = [self.start("prepare", TEST_SCRIPT=slow) for _ in range(3)]
        for copy in copies:
            self.assertEqual(self.finish(copy), {"failure": "", "usable": True})
        with open(self.at("inits")) as f:
            self.assertEqual(f.read(), "init\n")

    def test_a_copy_that_waits_too_long_makes_nothing(self):
        slow = self.script("open(%r, 'w').close(); time.sleep(4)" % self.at("up"))
        first = self.start("prepare", TEST_SCRIPT=slow)
        while not os.path.exists(self.at("up")):
            time.sleep(0.02)
        self.assert_nothing_made(self.do("prepare", TEST_WAIT="0.5"), "another copy")
        self.finish(first)

    # 5. A child that does not stop.

    def test_a_slow_init_is_stopped(self):
        # It ignores SIGTERM, so only SIGKILL stops it.
        slow = self.script("import signal; signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
                           "open(%r, 'w').write(str(os.getpid())); time.sleep(300)"
                           % self.at("pid"))
        self.assert_nothing_made(
            self.do("prepare", TEST_SCRIPT=slow, TEST_INIT_TIMEOUT="3"), "did not finish")
        with open(self.at("pid")) as f:
            with self.assertRaises(ProcessLookupError):
                os.kill(int(f.read()), 0)

    def test_a_child_that_stops_when_asked_still_timed_out(self):
        self.assertEqual(self.do("run", "trap 'exit 0' TERM; while :; do sleep 0.1; done"),
                         {"ok": False, "timedOut": True})
        self.assertEqual(self.do("run", "exit 0"), {"ok": True, "timedOut": False})

    # The rest of what the launch must leave alone.

    def test_a_deleted_index_does_not_come_back_by_itself(self):
        self.do("prepare")
        os.remove(self.inside)
        self.quit()
        self.assert_nothing_made(self.do("prepare"), "deleted from the vault")
        self.assertFalse(os.path.exists(self.inside))

    def test_a_file_in_the_bare_mount_point_is_not_a_mounted_vault(self):
        self.do("prepare")
        self.quit()
        open(self.at("support/mnt/lab-index.db.lock"), "w").close()
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertTrue(os.path.ismount(self.mount))


def main():
    """Four tests at a time: they share nothing, and most of the time goes to
    waiting for hdiutil. A name as an argument runs only that test."""
    names = sys.argv[1:] or unittest.defaultTestLoader.getTestCaseNames(Vault)
    Vault.setUpClass()
    try:
        with ThreadPoolExecutor(4) as pool:
            results = list(pool.map(lambda name: Vault(name).run(), names))
    finally:
        Vault.doClassCleanups()
    bad = [f for r in results for f in r.failures + r.errors]
    for test, trace in bad:
        print("FAILED %s\n%s" % (test, trace))
    print("Ran %d tests\n%s" % (len(names), "FAILED" if bad else "OK"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

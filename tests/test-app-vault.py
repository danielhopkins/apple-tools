#!/usr/bin/env python3
"""The app's vault at launch, offline: app/Sources/Vault.swift for real.

Each test has a support folder and a keychain FILE of its own in a temporary
folder, and real encrypted images made by hdiutil in it. The app's `Paths` is
replaced below, and it is the only place that names the real folder and the
real key, so neither can be reached from here. Nothing here runs the app.

    /usr/bin/python3 tests/test-app-vault.py
"""
import fcntl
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
    static var database: URL { Vault.database }
    static let logDirectory = supportDirectory
    static let indexSources = ["notes", "mail"]
    static let hdiutil = URL(fileURLWithPath: env["TEST_HDIUTIL"] ?? "/usr/bin/hdiutil")
    static let hdiutilTimeout = TimeInterval(env["TEST_HDIUTIL_TIMEOUT"] ?? "60")!
    static let unmountTimeout = TimeInterval(env["TEST_UNMOUNT_TIMEOUT"] ?? "20")!
    static let quitUnmountTimeout = TimeInterval(env["TEST_UNMOUNT_TIMEOUT"] ?? "10")!
    static let quitPatience = TimeInterval(env["TEST_QUIT_PATIENCE"] ?? "10")!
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

enum SearchService { static func reload() {} }
"""

MAIN = """
import Foundation

@main enum Main {
    /// Let the main actor work until `done`, as the app's run loop does.
    @MainActor static func spin(_ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(60)
        while !done(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    /// What happens to the app, or beside it, just before a step.
    static func interrupt(_ what: String) {
        let plain = Paths.plainDatabase.path
        switch what {
        case "kill": kill(getpid(), SIGKILL)
        case "unmount": Vault.unmount()
        case "forget": unlink(plain)
        case "forget-key": Vault.destroyKey()
        case "immutable": chflags(plain, UInt32(UF_IMMUTABLE))
        case "write":
            let result = Child.run(Paths.python, ["-c", \"\"\"
                import sqlite3, sys
                sqlite3.connect(sys.argv[1], timeout=0.2).execute("DELETE FROM record")
                \"\"\", plain])
            try! result.err.write(to: Paths.supportDirectory.appendingPathComponent("write-said"),
                                  atomically: true, encoding: .utf8)
        default: fatalError(what)
        }
    }

    @MainActor static func main() throws {
        var answer: [String: Any] = [:]
        switch CommandLine.arguments[1] {
        case "prepare":
            let wait = TimeInterval(Paths.env["TEST_WAIT"] ?? "60")!
            let launch = Vault.prepare(wait: wait) { line in
                guard let at = Paths.env["TEST_AT"], line.hasPrefix(at) else { return }
                interrupt(Paths.env["TEST_DO"]!)
            }
            answer = ["failure": launch.failure ?? "", "usable": launch.usable,
                      "notice": launch.notice ?? ""]
        case "database":
            answer = ["path": Paths.database.path]
        case "forget-key":
            Vault.destroyKey()
        case "erase":
            let wait = TimeInterval(Paths.env["TEST_WAIT"] ?? "60")!
            var said: [String] = []
            do { try Vault.erase(wait: wait, patience: 2) { said.append($0) }; answer = ["failure": ""] }
            catch { answer = ["failure": "\(error)"] }
            if let path = Paths.env["TEST_SAID"] {
                try said.joined(separator: "\\n").write(toFile: path, atomically: true, encoding: .utf8)
            }
        case "indexer":
            // Every way into the indexer, first before the launch is over.
            let indexer = Indexer()
            var finished = 0
            indexer.refresh { finished += 1 }
            indexer.switchModel(to: "invented") { finished += 1 }
            answer = ["early": indexer.isRunning, "finished": finished]
            indexer.blocked = false
            indexer.refresh()
            answer["late"] = indexer.isRunning
            let up = Paths.supportDirectory.appendingPathComponent("up").path
            spin { FileManager.default.fileExists(atPath: up) }
            var over = false
            indexer.halt { over = true }
            spin { over }
            indexer.refresh()
            answer["halted"] = over && !indexer.isRunning
        case "quit":
            // As `AppModel.willQuit`, with a search endpoint that `TEST_SEARCH` is.
            let search = Process()
            search.executableURL = Paths.python
            search.arguments = ["-c", Paths.env["TEST_SEARCH"] ?? "", Vault.databaseInVault.path]
            try search.run()
            let indexer = Indexer()
            indexer.blocked = false
            if Paths.env["TEST_SCRIPT"]!.hasPrefix(Paths.supportDirectory.path) { indexer.refresh() }
            for name in (Paths.env["TEST_UP"] ?? "").split(separator: " ") {
                let up = Paths.supportDirectory.appendingPathComponent(String(name)).path
                spin { FileManager.default.fileExists(atPath: up) }
            }
            let started = Date()
            Child.end(search)
            let closed = Vault.closeForQuit(indexer)
            answer = ["closed": closed, "seconds": Date().timeIntervalSince(started)]
        case "quit-launch":
            // The user quits while the launch attaches the image.
            DispatchQueue.global().async { _ = Vault.prepare { _ in } }
            let up = Paths.supportDirectory.appendingPathComponent("up").path
            spin { FileManager.default.fileExists(atPath: up) }
            let started = Date()
            answer = ["closed": Vault.closeForQuit(Indexer()),
                      "seconds": Date().timeIntervalSince(started)]
            // A launch that gets the lock only now.
            if Paths.env["TEST_LATE"] != nil { answer["late"] = Vault.prepare { _ in }.failure ?? "" }
        case "stop-nothing":
            Child.stop(Process(), SIGTERM)
            answer = ["alive": true]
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
               for n in ("Vault.swift", "VaultMove.swift", "KeychainItem.swift", "Child.swift", "Indexer.swift")],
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
        try:
            out, _ = process.communicate(timeout=120)
        except subprocess.TimeoutExpired:
            process.kill()
            raise
        self.assertEqual(process.returncode, 0)
        return json.loads(out)

    def do(self, *arguments, notice=False, **env):
        """`notice`: the test looks at it. No other launch may have one."""
        answer = self.finish(self.start(*arguments, **env))
        if arguments[0] == "prepare" and not notice:
            self.assertEqual(answer.pop("notice"), "")
        return answer

    def kill_at(self, step):
        process = self.start("prepare", TEST_AT=step, TEST_DO="kill")
        process.communicate(timeout=60)
        self.assertEqual(process.returncode, -9, step)

    def quit(self):
        """What the app does at quit. Every launch starts with it detached."""
        if os.path.ismount(self.mount):
            self.do("unmount")
            self.assertFalse(os.path.ismount(self.mount), "the image is still attached")

    def assert_gone(self, path):
        with open(path) as f:
            pid = int(f.read())
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(0.05)
        os.kill(pid, 9)
        self.fail("a child is still alive")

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
            self.insert(db, 0, records)
        db.close()

    def insert(self, db, first, count):
        names = [r[1] for r in db.execute("PRAGMA table_info(record)")
                 if r[3] and r[4] is None and not r[5]]
        for n in range(first, first + count):
            db.execute("INSERT INTO record (%s) VALUES (%s)" % (
                ",".join(names), ",".join("?" * len(names))),
                ["invented-%d" % n] * len(names))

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

    # A vault that does not open, with an old plaintext index beside it.

    def assert_nothing_is_indexed_into(self, answer, said):
        self.assertFalse(answer["usable"])
        self.assertIn(said, answer["failure"])
        self.assertNotIn("WARNING", answer["failure"])
        self.assertNotIn("next launch", answer["failure"])
        self.assertNotIn("Delete the Index", answer["failure"])
        self.assertEqual(self.do("database")["path"], self.inside)
        self.assertEqual(self.records(self.plain), 3)

    def make_both(self):
        self.do("prepare")
        self.quit()
        self.make_plain(3)

    def test_a_wrong_key_does_not_send_the_index_to_the_plaintext(self):
        self.make_both()
        key = self.do("key")["key"]
        self.do("forget-key")
        self.do("add", "a wrong key")
        self.assert_nothing_is_indexed_into(self.do("prepare"), "Authentication error")
        self.do("forget-key")
        self.assert_nothing_is_indexed_into(self.do("prepare"), "key is gone")
        self.do("add", key)
        self.assertTrue(self.do("prepare")["usable"])

    def test_a_locked_keychain_does_not_send_the_index_to_the_plaintext(self):
        self.make_both()
        self.assert_nothing_is_indexed_into(self.do("prepare", TEST_LOCKED="1"),
                                            "cannot read the vault key")

    def test_a_damaged_image_does_not_send_the_index_to_the_plaintext(self):
        self.make_both()
        shutil.rmtree(self.image)
        os.mkdir(self.image)
        self.assert_nothing_is_indexed_into(self.do("prepare"), "not recognized")

    def test_a_missing_drive_does_not_send_the_index_to_the_plaintext(self):
        self.make_both()
        shutil.rmtree(self.image)
        os.symlink("/Volumes/no such drive/index.sparsebundle", self.image)
        self.assert_nothing_is_indexed_into(self.do("prepare"), "No such file")

    def test_a_vault_that_goes_away_does_not_send_the_index_to_the_plaintext(self):
        self.make_both()
        self.assertTrue(self.do("prepare")["usable"])
        self.quit()
        self.assertEqual(self.do("database")["path"], self.inside)

    def test_nothing_is_indexed_before_the_launch_is_over_or_after_a_halt(self):
        script = self.script(
            "open(%r, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
            "if 'ingest' in sys.argv:\n"
            "    child = subprocess.Popen(['/bin/sleep', '300'])\n"
            "    open(%r, 'w').write(str(child.pid))\n"
            "    os.rename(%r, %r)\n"
            "    child.wait()\n" % (self.at("calls"), self.at("pid"), self.at("pid"),
                                    self.at("support/up")))
        self.assertEqual(self.do("indexer", TEST_SCRIPT=script),
                         {"early": False, "finished": 2, "late": True, "halted": True})
        with open(self.at("calls")) as f:
            self.assertEqual(sum("ingest" in line for line in f), 1)
        self.assert_gone(self.at("support/up"))

    def test_a_halt_kills_a_writer_that_does_not_listen_and_the_index_is_whole(self):
        self.make_plain(3)
        # A committed row, then a big transaction that is never committed.
        script = self.script(
            "import signal, sqlite3\n"
            "if 'ingest' not in sys.argv: sys.exit(1)\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "db = sqlite3.connect(%r)\n"
            "db.execute('PRAGMA cache_size = 10')\n"
            "db.execute('CREATE TABLE extra (b)')\n"
            "db.execute('INSERT INTO extra VALUES (1)')\n"
            "db.commit()\n"
            "for _ in range(2000): db.execute('INSERT INTO extra VALUES (randomblob(4000))')\n"
            "db.execute('DELETE FROM record')\n"
            "open(%r, 'w').write(str(os.getpid()))\n"
            "os.rename(%r, %r)\n"
            "time.sleep(300)\n" % (self.plain, self.at("pid"), self.at("pid"),
                                    self.at("support/up")))
        self.assertEqual(self.do("indexer", TEST_SCRIPT=script)["halted"], True)
        self.assert_gone(self.at("support/up"))
        with sqlite3.connect(self.plain) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchall(), [("ok",)])
            self.assertEqual(db.execute("SELECT COUNT(*) FROM extra").fetchone(), (1,))
        db.close()
        self.assertEqual(self.records(self.plain), 3)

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

    # An index from before the vault moves into it.

    DONE = {"failure": "", "notice": "", "usable": True}
    #: What the move says before each of its steps, up to the delete.
    STEPS = ("preparing", "creating the encrypted", "moving", "opening the vault again",
             "checking the copy", "putting", "deleting")

    def assert_moved(self, records, answer=None):
        self.assertEqual(answer or self.do("prepare", notice=True), self.DONE)
        self.assertEqual(self.do("database")["path"], self.inside)
        self.assertEqual(self.records(self.inside), records)
        self.assert_no_plaintext()
        self.quit()
        self.assert_no_plaintext()
        self.assertTrue(self.do("prepare")["usable"])
        self.assertEqual(self.records(self.inside), records)

    def assert_no_plaintext(self):
        """No file outside the image holds a row, under whatever name."""
        for folder, names, files in os.walk(self.support):
            names[:] = [n for n in names if not n.endswith(".sparsebundle")
                        and not os.path.ismount(os.path.join(folder, n))]
            for name in files:
                with open(os.path.join(folder, name), "rb") as f:
                    self.assertNotIn(b"invented-", f.read(), name)
        for name in os.listdir(self.support):
            self.assertNotIn(name, ("index.moving", "index.creating"))
            self.assertFalse(name.startswith("lab-index.db") and name != "lab-index.db.lock", name)

    def assert_still_plain(self, answer, said, records=3):
        self.assertEqual((answer["failure"], answer["usable"]), ("", True))
        self.assertIn(said, answer["notice"])
        self.assertIn(self.plain, answer["notice"])
        self.assertEqual(self.do("database")["path"], self.plain)
        self.assertEqual(self.records(self.plain), records)
        self.assertFalse(os.path.exists(self.inside + ".incoming"))

    def test_an_old_index_moves_in(self):
        self.make_plain(3)
        self.assert_moved(3)

    def test_an_old_index_moves_in_with_the_key_that_exists(self):
        self.make_plain(3)
        self.do("add", "an older key")
        self.assert_moved(3)
        self.assertEqual(self.do("key")["key"], "an older key")

    def leave_a_log(self, rows):
        """Add rows that are only in the -wal, as a writer that was killed does."""
        db = sqlite3.connect(self.plain)
        db.execute("PRAGMA wal_autocheckpoint = 0")
        self.insert(db, 3, rows)
        db.commit()
        for suffix in ("", "-wal", "-shm"):
            shutil.copy(self.plain + suffix, self.at("kept" + suffix))
        db.close()
        for suffix in ("", "-wal", "-shm"):
            os.rename(self.at("kept" + suffix), self.plain + suffix)

    def test_rows_that_are_only_in_the_log_move_too(self):
        self.make_plain(3)
        self.leave_a_log(5)
        self.assertGreater(os.path.getsize(self.plain + "-wal"), 0)
        self.assert_moved(8)

    def test_an_old_index_moves_into_a_vault_without_one(self):
        self.do("prepare")
        os.remove(self.inside)
        # A log without its database must not be played into the new one.
        self.make_plain(3)
        self.leave_a_log(5)
        shutil.move(self.plain + "-wal", self.inside + "-wal")
        os.remove(self.plain + "-shm")
        self.quit()
        self.assert_moved(3)

    def test_an_old_index_takes_the_place_of_an_empty_or_half_one(self):
        for half in (False, True):
            with self.subTest(half=half):
                self.do("prepare")
                if half:
                    for suffix in ("", "-wal", "-shm"):
                        if os.path.exists(self.inside + suffix):
                            os.remove(self.inside + suffix)
                    open(self.inside, "w").close()
                    open(self.at("support/index.creating"), "w").close()
                self.quit()
                self.make_plain(3)
                self.assert_moved(3)
                self.quit()
                self.do("erase")

    def test_a_second_index_is_kept_beside_the_one_in_the_vault(self):
        self.make_plain(3)
        self.do("prepare")
        self.quit()
        self.make_plain(5)
        self.assert_moved(3)
        kept = [n for n in os.listdir(self.mount) if ".old-" in n]
        self.assertEqual(len(kept), 1)
        self.assertEqual(self.records(os.path.join(self.mount, kept[0])), 5)
        subprocess.run(["/usr/bin/python3", INDEX, "--db", self.inside, "purge", "--yes"],
                       check=True, stdout=subprocess.DEVNULL, env=self.env)
        self.assertEqual([n for n in os.listdir(self.mount) if "lab-index" in n], [])

    def crash_loses_nothing(self, step, detached):
        self.make_plain(3)
        self.kill_at(step)
        last = step == "deleting"
        if detached:
            self.quit()
            # A vault that then does not open: only after the last step is the
            # plain file no longer the index.
            answer = self.do("prepare", notice=True, **self.hdiutil("exit 1"))
            if last:
                self.assertFalse(answer["usable"])
            else:
                self.assert_still_plain(answer, "hdiutil")
        if not (detached and last):
            self.assertEqual(self.records(self.do("database")["path"]), 3)
        self.assert_moved(3)
        self.assertEqual([n for n in os.listdir(self.mount)
                          if ".old-" in n or "incoming" in n], [])

    # One test for each, so that they run at the same time.
    for _step in STEPS:
        for _detached in (False, True):
            locals()["test_a_crash_before_%s%s" % (
                _step.replace(" ", "_"), "_and_a_vault_that_does_not_open" * _detached)] = (
                lambda self, step=_step, detached=_detached:
                self.crash_loses_nothing(step, detached))

    def test_a_crash_between_the_name_and_the_record_of_it(self):
        self.make_plain(3)
        self.kill_at("deleting")
        with open(self.at("support/index.moving"), "r+") as f:
            self.assertEqual(f.read(), "done")
            f.seek(0)
            f.write("moving")
            f.truncate()
        self.assert_moved(3)
        self.assertFalse([n for n in os.listdir(self.mount) if ".old-" in n])

    def test_an_old_index_that_changed_after_the_copy_is_not_just_deleted(self):
        self.make_plain(3)
        self.kill_at("deleting")
        with sqlite3.connect(self.plain) as db:
            self.insert(db, 3, 1)
        db.close()
        self.assert_moved(3)
        kept = [n for n in os.listdir(self.mount) if ".old-" in n]
        self.assertEqual([self.records(os.path.join(self.mount, n)) for n in kept], [4])

    def test_a_quit_during_the_move_cannot_detach_the_vault(self):
        self.make_plain(3)
        self.assert_moved(3, self.do("prepare", notice=True, TEST_AT="checking the copy",
                                     TEST_DO="unmount"))

    # Only a copy that was read back from the closed and opened vault counts.

    def make_two(self):
        """In the vault 8 rows, 5 of them only in its log. Outside 7 others."""
        self.make_plain(3)
        self.leave_a_log(5)
        self.do("prepare")
        # The move emptied the log, so put the files in as a writer left them.
        self.make_plain(3)
        self.leave_a_log(5)
        for suffix in ("", "-wal", "-shm"):
            if os.path.exists(self.inside + suffix):
                os.remove(self.inside + suffix)
            shutil.move(self.plain + suffix, self.inside + suffix)
        self.make_plain(0)
        with sqlite3.connect(self.plain) as db:
            self.insert(db, 100, 7)
        db.close()

    def indexes(self):
        """The rows of each index in the vault."""
        return sorted(self.records(os.path.join(self.mount, n)) for n in os.listdir(self.mount)
                      if n == "lab-index.db" or (".old-" in n and n[-4:] not in ("-wal", "-shm")))

    def detach_loses_nothing(self, step):
        self.make_two()
        self.do("prepare", notice=True, TEST_AT=step, TEST_DO="unmount")
        self.quit()
        self.assertEqual(self.do("prepare", notice=True), self.DONE)
        self.assertEqual(self.records(self.inside), 8)
        self.assertEqual(self.indexes(), [7, 8])
        self.assert_no_plaintext()

    for _step in STEPS:
        if not _step.startswith("creating"):
            locals()["test_a_detach_before_%s_loses_nothing" % _step.replace(" ", "_")] = (
                lambda self, step=_step: self.detach_loses_nothing(step))

    def test_an_open_vault_without_its_key_takes_nothing_in(self):
        self.do("prepare")
        key = self.do("key")["key"]
        self.make_plain(3)
        self.do("forget-key")
        self.assert_still_plain(self.do("prepare", notice=True), "key is gone")
        self.do("add", "a wrong key")
        self.assert_still_plain(self.do("prepare", notice=True), "does not open the image")
        # It was not closed, because nothing could open it again.
        self.assertTrue(os.path.ismount(self.mount))
        self.do("forget-key")
        self.do("add", key)
        self.assert_moved(3)

    def test_a_key_that_goes_away_during_the_move_stops_it(self):
        self.make_plain(3)
        answer = self.do("prepare", notice=True, TEST_AT="opening the vault again",
                         TEST_DO="forget-key")
        self.assert_still_plain(answer, "key is gone")

    def test_an_exact_copy_in_an_open_vault_without_its_key_is_not_enough(self):
        self.make_plain(3)
        self.kill_at("deleting")
        self.do("forget-key")
        self.assertIn("key is gone", self.do("prepare", notice=True)["notice"])
        self.assertEqual(self.records(self.plain), 3)

    def test_an_open_vault_without_its_image_takes_nothing_in(self):
        self.do("prepare")
        self.make_plain(3)
        os.rename(self.image, self.at("elsewhere"))
        self.assertIn("image is gone", self.do("prepare", notice=True)["notice"])
        self.assertEqual(self.records(self.plain), 3)
        self.assertFalse(os.path.lexists(self.image))
        os.rename(self.at("elsewhere"), self.image)
        self.quit()
        self.assert_moved(3)

    def flush_fails(self, copied):
        self.make_plain(3)
        if copied:
            self.kill_at("deleting")
        else:
            os.rename(self.plain, self.at("later"))
            self.do("prepare")
            os.rename(self.at("later"), self.plain)
        self.quit()
        # A part of the image that cannot be opened to flush it.
        part = os.path.join(self.image, "unreadable")
        open(part, "w").close()
        os.chmod(part, 0)
        answer = self.do("prepare", notice=True)
        self.assertTrue(answer["usable"])
        self.assertIn("cannot flush", answer["notice"])
        self.assertEqual(self.records(self.plain), 3)
        os.remove(part)
        self.assert_moved(3)
        self.assertEqual(self.indexes(), [3])

    def test_a_flush_that_fails_stops_the_delete(self):
        self.flush_fails(copied=False)

    def test_a_flush_that_fails_stops_the_delete_that_was_left(self):
        self.flush_fails(copied=True)

    def test_a_vault_that_does_not_close_cleanly_stops_the_delete(self):
        self.make_plain(3)
        half = self.hdiutil('/usr/bin/hdiutil "$@"; code=$?\n'
                            '[ "$1" = detach ] && { echo "still attached" >&2; exit 1; }\n'
                            'exit $code')
        half["TEST_HDIUTIL_TIMEOUT"] = "60"
        self.assert_still_plain(self.do("prepare", notice=True, **half), "still attached")
        # The vault is open again all the same.
        self.assertTrue(os.path.ismount(self.mount))
        self.assert_moved(3)

    def closed_for_good(self, times, status=1):
        """After a detach, `attach` fails this many times, or says it did not."""
        return dict(self.hdiutil(
            'left="%s"\n'
            'if [ "$1" = attach ] && [ -s "$left" ]; then\n'
            '  sed -i "" 1d "$left"; echo "attach failed - Resource busy" >&2; exit %d\n'
            'fi\n'
            '[ "$1" = detach ] && yes | head -%d > "$left"\n'
            'exec /usr/bin/hdiutil "$@"' % (self.at("left"), status, times)), TEST_HDIUTIL_TIMEOUT="60")

    def assert_closed_and_nothing_lost(self, plain):
        answer = self.do("prepare", **self.closed_for_good(1000))
        self.assertFalse(answer["usable"])
        for said in ("did not open again", "Resource busy", "Nothing is lost", "next launch"):
            self.assertIn(said, answer["failure"])
        self.assertNotIn("elete", answer["failure"])
        self.assertFalse(os.path.ismount(self.mount))
        self.assertEqual(self.records(self.plain), plain)

    def test_a_vault_that_stays_closed_is_not_a_deleted_index(self):
        self.make_two()
        self.assert_closed_and_nothing_lost(plain=7)
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(self.indexes(), [7, 8])

    def test_a_vault_that_stays_closed_before_the_last_delete(self):
        self.make_plain(3)
        self.kill_at("deleting")
        self.assert_closed_and_nothing_lost(plain=3)
        self.assert_moved(3)
        self.assertEqual(self.indexes(), [3])

    def test_an_attach_that_only_says_it_worked_is_not_tried_for_ever(self):
        self.make_two()
        process = self.start("prepare", **self.closed_for_good(1000, status=0))
        try:
            out, _ = process.communicate(timeout=40)
        finally:
            process.kill()
        self.assertIn("the volume is not there", json.loads(out)["failure"])
        with open(self.at("left")) as f:
            self.assertGreater(len(f.readlines()), 980)
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(self.indexes(), [7, 8])

    def test_a_vault_that_opens_at_the_second_try(self):
        self.make_plain(3)
        self.assert_moved(3, self.do("prepare", notice=True, **self.closed_for_good(1)))

    def test_an_answer_about_the_key_that_nobody_knows_stops_before_the_copy(self):
        self.make_plain(3)
        odd = dict(self.hdiutil('[ "$1" = imageinfo ] && { echo "odd" >&2; exit 1; }\n'
                                'exec /usr/bin/hdiutil "$@"'), TEST_HDIUTIL_TIMEOUT="60")
        # It would be killed at the copy.
        self.assert_still_plain(self.do("prepare", notice=True, TEST_AT="moving",
                                        TEST_DO="kill", **odd), "odd")
        self.assert_moved(3)

    def lose_the_name(self):
        """What a power loss can leave: the delete, but not the rename."""
        self.make_plain(3)
        self.kill_at("deleting")
        os.rename(self.inside, self.inside + ".incoming")
        os.remove(self.plain)

    def test_the_only_copy_is_the_index_whatever_its_name(self):
        self.lose_the_name()
        self.assert_moved(3)
        self.assertEqual(self.indexes(), [3])

    def test_the_only_copy_is_never_deleted(self):
        self.lose_the_name()
        with open(self.inside + ".incoming", "r+b") as f:
            f.write(b"not a database")
        for word in ("done", "moving"):
            with self.subTest(word):
                with open(self.at("support/index.moving"), "w") as f:
                    f.write(word)
                answer = self.do("prepare")
                self.assertFalse(answer["usable"])
                self.assertNotIn("Delete the Index", answer["failure"])
                self.assertTrue(os.path.exists(self.inside + ".incoming"))

    def test_a_record_of_an_earlier_run_deletes_nothing(self):
        self.make_two()
        with open(self.at("support/index.moving"), "w") as f:
            f.write("done")
        self.assertEqual(self.do("prepare", notice=True), self.DONE)
        self.assertEqual(self.indexes(), [7, 8])

    def test_an_empty_index_that_is_open_is_not_replaced(self):
        self.do("prepare")
        self.make_plain(3)
        db = sqlite3.connect(self.inside)
        db.execute("SELECT COUNT(*) FROM record").fetchone()
        self.assertIn("another program uses", self.do("prepare", notice=True)["notice"])
        self.insert(db, 0, 1)
        db.commit()
        db.close()
        self.assertEqual(self.do("prepare", notice=True), self.DONE)
        self.assertEqual(self.indexes(), [1, 3])

    def test_the_space_is_checked_on_the_disk_of_the_image(self):
        self.do("prepare")
        self.quit()
        small, disk = self.at("small.dmg"), self.at("disk")
        subprocess.run(["/usr/bin/hdiutil", "create", "-size", "100m", "-fs", "APFS", small],
                       check=True, capture_output=True)
        subprocess.run(["/usr/bin/hdiutil", "attach", small, "-nobrowse", "-mountpoint", disk],
                       check=True, capture_output=True)
        try:
            shutil.move(self.image, disk + "/index.sparsebundle")
            os.symlink(disk + "/index.sparsebundle", self.image)
            self.make_plain(3)
            self.assert_still_plain(self.do("prepare", notice=True), "free disk space")
        finally:
            self.quit()
            subprocess.run(["/usr/bin/hdiutil", "detach", disk], check=True, capture_output=True)

    def test_purge_finds_what_is_left_without_an_index(self):
        for suffix in (".old-1", ".incoming"):
            open(self.plain + suffix, "w").close()
        subprocess.run(["/usr/bin/python3", INDEX, "--db", self.plain, "purge", "--yes"],
                       check=True, stdout=subprocess.DEVNULL, env=self.env)
        self.assertEqual(os.listdir(self.support), [])

    def test_an_index_that_is_deleted_during_the_move_stays_deleted(self):
        self.make_plain(3)
        answer = self.do("prepare", TEST_AT="checking the copy", TEST_DO="forget")
        self.assertFalse(answer["usable"])
        self.assertFalse(os.path.exists(self.inside))
        self.assertFalse(os.path.exists(self.inside + ".incoming"))

    def test_an_index_in_use_does_not_move_yet(self):
        self.make_plain(3)
        db = sqlite3.connect(self.plain)
        db.execute("SELECT COUNT(*) FROM record").fetchone()
        self.assert_still_plain(self.do("prepare", notice=True), "another program uses")
        db.close()
        with open(self.plain + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assert_still_plain(self.do("prepare", notice=True), "indexing run")
        self.assertFalse(os.path.lexists(self.image))
        self.assert_moved(3)

    def test_nobody_writes_to_the_old_index_during_the_move(self):
        self.make_plain(3)
        self.assert_moved(3, self.do("prepare", notice=True, TEST_AT="putting",
                                     TEST_DO="write"))
        with open(self.at("support/write-said")) as f:
            self.assertIn("locked", f.read())

    def test_a_vault_that_cannot_be_made_leaves_the_old_index_in_use(self):
        self.make_plain(3)
        self.assert_still_plain(self.do("prepare", notice=True, **self.hdiutil("exit 1")),
                                "hdiutil create failed")
        self.do("add", "an older key")
        self.assert_still_plain(self.do("prepare", notice=True, TEST_LOCKED="1"),
                                "cannot read the vault key")
        self.assertFalse(os.path.lexists(self.image))
        open(self.mount, "w").close()
        self.assert_still_plain(self.do("prepare", notice=True), "mnt")
        # Now there is an image, and it still does not mount.
        self.assertTrue(os.path.isdir(self.image))
        self.assert_still_plain(self.do("prepare", notice=True), "mnt")
        os.remove(self.mount)
        self.assert_moved(3)

    def test_a_damaged_old_index_stays(self):
        self.make_plain(400)
        with sqlite3.connect(self.plain) as db:
            root, size = db.execute("SELECT rootpage, (SELECT page_size FROM pragma_page_size)"
                                    " FROM sqlite_master WHERE name = 'record_tool'").fetchone()
            db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        db.close()
        with open(self.plain, "r+b") as f:
            f.seek((root - 1) * size + 8)
            f.write(b"\xff" * 64)
        answer = self.do("prepare", notice=True)
        self.assertTrue(answer["usable"])
        self.assertIn("damaged", answer["notice"])
        self.assertTrue(os.path.exists(self.plain))
        self.assertFalse(os.path.exists(self.inside))

    def test_an_index_that_does_not_fit_stays(self):
        self.make_plain(3)
        self.do("add", "an older key")
        subprocess.run(["/usr/bin/hdiutil", "create", "-size", "20m", "-type", "SPARSEBUNDLE",
                        "-fs", "APFS", "-encryption", "AES-256", "-stdinpass", self.image],
                       input=b"an older key", check=True, capture_output=True)
        with sqlite3.connect(self.plain) as db:
            db.execute("CREATE TABLE big (b)")
            db.execute("INSERT INTO big VALUES (randomblob(40000000))")
        db.close()
        self.assert_still_plain(self.do("prepare", notice=True), "No space left")
        self.assertFalse([n for n in os.listdir(self.mount) if "lab-index" in n])

    def test_a_disk_without_space_stops_the_move_before_it_starts(self):
        small = self.at("small.dmg")
        subprocess.run(["/usr/bin/hdiutil", "create", "-size", "60m", "-fs", "APFS", small],
                       check=True, capture_output=True)
        os.chmod(self.support, 0o700)
        subprocess.run(["/usr/bin/hdiutil", "attach", small, "-nobrowse", "-mountpoint",
                        self.support], check=True, capture_output=True)
        try:
            self.make_plain(3)
            self.assert_still_plain(self.do("prepare", notice=True), "free disk space")
            self.assertFalse(os.path.lexists(self.image))
        finally:
            subprocess.run(["/usr/bin/hdiutil", "detach", self.support], check=True,
                           capture_output=True)

    def test_a_link_does_not_move(self):
        self.make_plain(3)
        real = self.at("elsewhere.db")
        os.rename(self.plain, real)
        os.symlink(real, self.plain)
        self.assert_still_plain(self.do("prepare", notice=True), "is a link")
        os.remove(self.plain)
        os.link(real, self.plain)
        self.assert_still_plain(self.do("prepare", notice=True), "second name")
        os.remove(real)
        self.assert_moved(3)

    def test_an_old_index_that_cannot_be_deleted_is_not_used_again(self):
        self.make_plain(3)
        # The immutable flag also stops the move itself, so it comes late.
        answer = self.do("prepare", notice=True, TEST_AT="deleting", TEST_DO="immutable")
        self.addCleanup(lambda: os.path.lexists(self.plain) and os.chflags(self.plain, 0))
        self.assertTrue(answer["usable"])
        self.assertIn("cannot delete", answer["notice"])
        self.assertEqual(self.do("database")["path"], self.inside)
        self.quit()
        self.assertEqual(self.do("database")["path"], self.inside)
        os.chflags(self.plain, 0)

    def test_a_log_without_its_database_is_deleted(self):
        self.make_plain(3)
        self.do("prepare")
        for suffix in ("-wal", "-shm"):
            with open(self.plain + suffix, "w") as f:
                f.write("invented-0")
        self.assert_moved(3)

    def test_two_copies_move_one_index(self):
        self.make_plain(3)
        for copy in [self.start("prepare") for _ in range(3)]:
            self.assertEqual(self.finish(copy), self.DONE)
        self.assert_moved(3)
        self.assertFalse([n for n in os.listdir(self.mount) if ".old-" in n])

    # A link in the place of the plaintext index.

    def test_a_broken_link_at_the_plaintext_index_says_so(self):
        os.symlink("/Volumes/no such drive/lab-index.db", self.plain)
        self.do("add", "an older key")
        answer = self.do("prepare")
        self.assertFalse(answer["usable"])
        self.assertIn("is a link to a file that is not there", answer["failure"])
        self.assertNotIn("Delete", answer["failure"])
        self.assertTrue(os.path.islink(self.plain))
        self.assertFalse(os.path.lexists(self.image))
        self.assertEqual(self.do("key")["key"], "an older key")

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
            self.assertEqual(self.finish(copy), self.DONE)
        with open(self.at("inits")) as f:
            self.assertEqual(f.read(), "init\n")

    def test_a_copy_that_waits_too_long_makes_nothing(self):
        slow = self.script("open(%r, 'w').close(); time.sleep(4)" % self.at("up"))
        first = self.start("prepare", TEST_SCRIPT=slow)
        while not os.path.exists(self.at("up")):
            time.sleep(0.02)
        self.assert_nothing_made(self.do("prepare", TEST_WAIT="0.5"), "another copy")
        self.finish(first)

    def test_a_lock_that_cannot_work_is_an_error_at_once(self):
        os.mkfifo(self.at("support/vault.lock"))
        started = time.time()
        self.assert_nothing_made(self.do("prepare"), "cannot lock")
        self.assertLess(time.time() - started, 5)

    # hdiutil that does not end, or talks too much.

    def hdiutil(self, body):
        path = self.at("hdiutil")
        with open(path, "w") as f:
            f.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, 0o755)
        return dict(TEST_HDIUTIL=path, TEST_HDIUTIL_TIMEOUT="2")

    def test_a_creation_that_hangs_leaves_no_image(self):
        hangs = self.hdiutil('for half; do :; done; mkdir "$half"; sleep 300')
        self.assert_nothing_made(self.do("prepare", **hangs), "create did not finish")
        self.assertFalse(os.path.lexists(self.image))
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(sorted(n for n in os.listdir(self.support) if "sparse" in n),
                         ["index.sparsebundle"])

    def test_a_mount_that_hangs_leaves_the_image_alone(self):
        self.make_both()
        self.assert_nothing_is_indexed_into(
            self.do("prepare", **self.hdiutil("sleep 300")), "attach did not finish")
        self.assertTrue(self.do("prepare")["usable"])
        self.assertEqual(self.records(self.inside), 3)

    def test_a_detach_that_hangs_does_not_hold_the_quit(self):
        self.do("prepare")
        hangs = dict(self.hdiutil("sleep 300"), TEST_HDIUTIL_TIMEOUT="60",
                     TEST_UNMOUNT_TIMEOUT="1")
        started = time.time()
        self.do("unmount", **hangs)
        self.assertLess(time.time() - started, 20)
        self.assertTrue(os.path.ismount(self.mount))

    # The quit.

    HOLDS = ("import os, signal, sqlite3, sys, time\n"
             "%s\n"
             "db = sqlite3.connect(sys.argv[%d])\n"
             "db.execute('SELECT COUNT(*) FROM record').fetchone()\n"
             "open(%r, 'w').write(str(os.getpid()))\n"
             "os.rename(%r, %r)\n"
             "time.sleep(300)\n")
    DEAF = "signal.signal(signal.SIGTERM, signal.SIG_IGN)"

    def holds(self, name, argument, before=""):
        """A program that has the index open and says so in support/`name`."""
        half = self.at(name)
        return self.HOLDS % (before, argument, half, half, self.at("support/" + name))

    def writer(self, before=""):
        # In the support folder: that tells "quit" to start a cycle.
        path = self.at("support/index.py")
        with open(path, "w") as f:
            f.write("import sys\nif 'ingest' not in sys.argv: sys.exit(1)\n"
                    + self.holds("up", 2, before))
        return path

    def assert_closed_at_quit(self, **env):
        answer = self.do("quit", **env)
        self.assertTrue(answer["closed"])
        self.assertFalse(os.path.ismount(self.mount))
        self.assertFalse(os.path.exists(self.at("support/vault.log")))
        return answer["seconds"]

    def test_a_quit_during_an_ingest_closes_the_vault(self):
        for before in ("", self.DEAF):
            with self.subTest(before):
                self.do("prepare")
                self.assert_closed_at_quit(TEST_SCRIPT=self.writer(before), TEST_UP="up")
                self.assert_gone(self.at("support/up"))
                os.remove(self.at("support/up"))
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(self.records(self.inside), 0)

    def test_a_quit_ends_a_search_endpoint_that_does_not_listen(self):
        self.do("prepare")
        self.assert_closed_at_quit(TEST_SEARCH=self.holds("search", 1, self.DEAF),
                                   TEST_UP="search")
        self.assert_gone(self.at("support/search"))

    def test_a_quit_waits_for_a_reader_that_ends_by_itself(self):
        self.do("prepare")
        with open(self.inside) as f:
            reader = subprocess.Popen(["/bin/sleep", "3"], stdin=f)
        self.addCleanup(reader.wait)
        self.assert_closed_at_quit()

    def test_a_quit_ends_and_says_that_the_vault_is_still_open(self):
        self.do("prepare")
        with open(self.inside, "rb"):
            answer = self.do("quit", TEST_QUIT_PATIENCE="2")
        self.assertFalse(answer["closed"])
        self.assertLess(answer["seconds"], 15)
        self.assertTrue(os.path.ismount(self.mount))
        with open(self.at("support/vault.log")) as f:
            said = f.read()
        self.assertIn("still open", said)
        self.assertIn("Resource busy", said)

    def test_a_quit_ends_when_hdiutil_does_not(self):
        self.do("prepare")
        answer = self.do("quit", TEST_UNMOUNT_TIMEOUT="1", TEST_QUIT_PATIENCE="1",
                         **self.hdiutil("trap '' TERM; while :; do sleep 1; done"))
        self.assertFalse(answer["closed"])
        # One try: 1 second, 5 for SIGTERM, and SIGKILL.
        self.assertLess(answer["seconds"], 15)

    def test_a_quit_says_that_the_image_can_still_be_attached(self):
        self.do("prepare")
        answer = self.do("quit", **self.hdiutil(
            "/usr/bin/hdiutil \"$@\"; echo 'invented reason' >&2; exit 1"))
        self.assertFalse(os.path.ismount(self.mount))
        self.assertFalse(answer["closed"])
        with open(self.at("support/vault.log")) as f:
            self.assertIn("can still be attached: invented reason", f.read())

    def quit_at_attach(self, number, **env):
        """Quit while the attach with this number runs. It takes two seconds more."""
        fake = self.hdiutil(
            "[ $1 = attach ] || exec /usr/bin/hdiutil \"$@\"\n"
            "echo >> '%(n)s'\n"
            "[ $(wc -l < '%(n)s') -eq %(number)d ] || exec /usr/bin/hdiutil \"$@\"\n"
            "touch '%(up)s'; sleep 2\n"
            "/usr/bin/hdiutil \"$@\"; touch '%(over)s'"
            % {"n": self.at("attached"), "number": number, "up": self.at("support/up"),
               "over": self.at("over")})
        # More time than the app gives: `hdiutil` is slow on a busy Mac, and
        # other tests look at the limits.
        answer = self.do("quit-launch", **dict(
            fake, TEST_HDIUTIL_TIMEOUT="60", TEST_QUIT_PATIENCE="50", TEST_UNMOUNT_TIMEOUT="50", **env))
        # Without the wait, it goes on after the app.
        deadline = time.time() + 20
        while not os.path.exists(self.at("over")) and time.time() < deadline:
            time.sleep(0.1)
        time.sleep(0.5)
        self.assertFalse(os.path.ismount(self.mount), "mounted without the app")
        self.assertTrue(answer["closed"])
        return answer

    def test_a_quit_while_the_first_launch_mounts_the_vault(self):
        self.assertIn("quitting", self.quit_at_attach(1, TEST_LATE="1")["late"])
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(self.records(self.inside), 0)

    def test_a_quit_while_a_move_mounts_the_vault(self):
        for number in (1, 2):
            with self.subTest(number):
                self.make_plain(3)
                self.quit_at_attach(number)
                # It stopped, and did not do the rest of the move first.
                self.assertTrue(os.path.exists(self.plain))
                self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
                self.assertEqual(self.records(self.inside), 3)
                self.assertFalse(os.path.lexists(self.plain))
                self.do("erase")
                for name in ("attached", "over", "support/up"):
                    os.remove(self.at(name))

    def test_a_quit_does_not_wait_for_the_lock_for_ever(self):
        self.do("prepare")
        with open(self.at("support/vault.lock"), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            answer = self.do("quit", TEST_QUIT_PATIENCE="1")
        self.assertFalse(answer["closed"])
        self.assertLess(answer["seconds"], 5)
        with open(self.at("support/vault.log")) as f:
            self.assertIn("still opening it", f.read())

    def test_a_vault_that_a_crash_left_open_is_used_and_closed(self):
        self.do("prepare")
        # `do` ends without a quit, as a crash does.
        self.assertTrue(os.path.ismount(self.mount))
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assert_closed_at_quit()

    def test_a_lot_of_output_does_not_hang(self):
        loud = self.hdiutil("exec 0<&-; head -c 300000 /dev/zero | tr '\\0' x >&2; exit 1")
        self.assert_nothing_made(self.do("prepare", **dict(loud, TEST_HDIUTIL_TIMEOUT="30")),
                                 "xxx")

    # Delete the Index.

    def test_erase_removes_everything_and_the_next_launch_starts_again(self):
        self.make_both()
        self.do("prepare")
        key = self.do("key")["key"]
        half = self.at("support/index.new.sparsebundle")
        os.makedirs(half + "/bands")
        self.assertEqual(self.do("erase"), {"failure": ""})
        self.assertEqual(self.do("key")["key"], "")
        for path in (self.image, half, self.plain, self.inside):
            self.assertFalse(os.path.lexists(path), path)
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertNotIn(self.do("key")["key"], ("", key))

    def test_erase_waits_for_another_copy_but_not_for_ever(self):
        self.do("prepare")
        self.quit()
        with open(self.at("support/vault.lock"), "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            started = time.time()
            said = self.do("erase", TEST_WAIT="1")["failure"]
            self.assertLess(time.time() - started, 20)
            self.assertIn("another copy of AppleTools", said)
            self.assertIn("files of the index are still there", said)
            self.assertIn("can have made a new key", said)
            self.assertNotIn("the key is deleted", said)
            # The key goes at once, whoever has the lock.
            self.assertEqual(self.do("key")["key"], "")
            self.assertTrue(os.path.isdir(self.image))
            # The other copy makes a key while this one waits.
            waiting = self.start("erase", TEST_SAID=self.at("said"))
            time.sleep(1)
            self.do("add", "a key of the other copy")
        self.assertEqual(self.finish(waiting), {"failure": ""})
        with open(self.at("said")) as f:
            self.assertEqual(f.read().split("\n"),
                             ["waiting for another copy of AppleTools…", "deleting the index…"])
        self.assertEqual(self.do("key")["key"], "")
        self.assertFalse(os.path.lexists(self.image))

    def test_erase_without_a_lock_file_does_not_blame_another_copy(self):
        self.do("prepare")
        self.quit()
        os.remove(self.at("support/vault.lock"))
        os.mkdir(self.at("support/vault.lock"))
        said = self.do("erase")["failure"]
        self.assertIn("Is a directory", said)
        self.assertIn("files of the index are still there", said)
        self.assertNotIn("copy can", said)
        self.assertTrue(os.path.isdir(self.image))

    def test_erase_with_a_detach_that_hangs_does_not_blame_another_process(self):
        self.do("prepare")
        said = self.do("erase", TEST_UNMOUNT_TIMEOUT="3", **self.hdiutil("sleep 300"))["failure"]
        self.assertIn("detach did not finish in 3 seconds", said)
        self.assertNotIn("process", said)
        self.assertTrue(os.path.isdir(self.image))

    def test_erase_deletes_the_plain_index_before_an_image_that_it_cannot_delete(self):
        self.make_plain(3)
        for half in (self.image, self.at("support/index.new.sparsebundle")):
            os.mkdir(half)
            stuck = half + "/token"
            open(stuck, "w").close()
            os.chflags(stuck, stat.UF_IMMUTABLE)
            self.addCleanup(lambda p=stuck: os.path.exists(p) and os.chflags(p, 0))
        self.assertNotEqual(self.do("erase")["failure"], "")
        self.assertFalse(os.path.lexists(self.plain))

    def test_erase_keeps_an_image_that_is_in_use(self):
        self.do("prepare")
        with open(self.inside, "rb"):
            self.assertIn("Resource busy", self.do("erase")["failure"])
            self.assertTrue(os.path.isdir(self.image))
            self.assertEqual(self.do("key")["key"], "")
        self.quit()
        self.assertEqual(self.do("erase"), {"failure": ""})
        self.assertFalse(os.path.lexists(self.image))

    # 5. A child that does not stop.

    def test_a_slow_init_is_stopped(self):
        # It ignores SIGTERM, so only SIGKILL stops it.
        slow = self.script("import signal; signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
                           "open(%r, 'w').write(str(os.getpid())); time.sleep(300)"
                           % self.at("pid"))
        self.assert_nothing_made(
            self.do("prepare", TEST_SCRIPT=slow, TEST_INIT_TIMEOUT="3"), "did not finish")
        self.assert_gone(self.at("pid"))

    def test_a_child_that_never_started_is_not_the_app(self):
        # In a session of its own: without the guard it stops its whole group.
        done = subprocess.run([self.tool, "stop-nothing"], env=self.env, start_new_session=True,
                              stdout=subprocess.PIPE)
        self.assertEqual((done.returncode, done.stdout), (0, b'{"alive":true}'))

    def test_what_a_child_started_is_stopped_too(self):
        for leader in ("wait", "exit 0"):
            with self.subTest(leader):
                started = time.time()
                answer = self.do("run", "sleep 300 & echo $! > '%s'; %s"
                                 % (self.at("pid"), leader))
                self.assertEqual(answer, {"ok": False, "timedOut": True})
                self.assertLess(time.time() - started, 10)
                self.assert_gone(self.at("pid"))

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

    def test_an_index_in_the_bare_mount_point_is_not_the_index(self):
        self.make_plain(3)
        os.mkdir(self.mount)
        shutil.copy(self.plain, self.inside)
        self.assertEqual(self.do("database")["path"], self.plain)
        os.rename(self.plain, self.at("later"))
        os.remove(self.inside)
        self.do("prepare")
        self.quit()
        shutil.copy(self.at("later"), self.inside)
        self.assertFalse(os.path.exists(self.do("database")["path"]))
        answer = self.do("prepare", **self.hdiutil("exit 1"))
        self.assertFalse(answer["usable"])
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertEqual(self.do("database")["path"], self.inside)
        self.assertEqual(self.records(self.inside), 0)

    def test_a_file_in_the_bare_mount_point_is_not_a_mounted_vault(self):
        self.do("prepare")
        self.quit()
        open(self.at("support/mnt/lab-index.db.lock"), "w").close()
        self.assertEqual(self.do("prepare"), {"failure": "", "usable": True})
        self.assertTrue(os.path.ismount(self.mount))


def main():
    """Eight tests at a time: they share nothing, and most of the time goes to
    waiting for hdiutil. A name as an argument runs only that test."""
    names = sys.argv[1:] or unittest.defaultTestLoader.getTestCaseNames(Vault)
    Vault.setUpClass()
    try:
        with ThreadPoolExecutor(8) as pool:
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

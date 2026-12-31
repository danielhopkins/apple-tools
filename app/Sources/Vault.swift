// Encryption at rest, for a file that holds the plaintext of every email.
//
// 🛑 SQLCIPHER IS NOT AVAILABLE TO THIS ARCHITECTURE, and the design doc named
// it without checking. Two processes open the index: `index.py`, which uses
// Python's STDLIB `sqlite3`, and `vec`, which uses the system `SQLite3` module.
// Neither can open a SQLCipher file. Reaching it would mean a C extension in
// Python — against the stdlib-only rule the ingest path is built on — and
// vendoring SQLCipher into `vec`. That is a rewrite of the ingest path, not an
// encryption option.
//
// So the index moves into an ENCRYPTED APFS DISK IMAGE. Both readers then see
// an ordinary SQLite file on a mounted volume, and neither changes at all.
//
// 🛑 BE HONEST ABOUT WHAT THIS BUYS. It protects the index AT REST:
//
//   ✅ a Time Machine or cloud backup copies ciphertext
//   ✅ a stolen disk gives up nothing
//   ✅ deleting the key makes 812 MB of decoded mail inert — real revocation,
//      which is what `lab/SECURITY.md` asks for and never had
//   🛑 WHILE MOUNTED, any process running as this user can still read it
//
// That last line is the same exposure the plaintext file always had, now
// limited to the time the volume is mounted: from the launch to the quit, and
// longer after a crash, or when another program holds the index at the quit.
// See `closeForQuit`. It is an
// improvement and it is not a solution. Anything stronger needs the readers
// themselves to hold a key, which is the SQLCipher work above.

import Foundation
import os
import Security

@MainActor
final class Vault: ObservableObject {
    enum State: Equatable {
        case absent           // no image yet; the index is a plain file
        case locked           // the image exists and is not mounted
        case mounted
        case failed(String)
    }

    @Published private(set) var state: State = .absent

    nonisolated static let volumeName = "AppleToolsIndex"
    /// ⚠️ `-nobrowse` and a private mount point, so the volume never appears in
    /// the Finder sidebar. A user ejecting it by hand would take the index out
    /// from under a running ingest.
    nonisolated static var mountPoint: URL {
        Paths.supportDirectory.appendingPathComponent("mnt", isDirectory: true)
    }
    nonisolated static var image: URL {
        Paths.supportDirectory.appendingPathComponent("index.sparsebundle")
    }
    /// The image while it is made. See `create`.
    nonisolated static var newImage: URL {
        Paths.supportDirectory.appendingPathComponent("index.new.sparsebundle")
    }
    /// Where the index lives once the vault holds it.
    nonisolated static var databaseInVault: URL {
        mountPoint.appendingPathComponent("lab-index.db")
    }

    /// The index, wherever it is. See `Paths.database`.
    ///
    /// 🛑 WITH AN IMAGE THAT IS NOT MOUNTED, THE ANSWER IS THE VAULT, where
    /// nothing is. The plaintext path would send the next ingest into an old
    /// plaintext index, outside the encryption, as soon as a mount failed or
    /// somebody detached the volume.
    ///
    /// ⚠️ Except while a move into the vault is not finished. The plain file is
    /// then the only index, and `index.moving` says so.
    nonisolated static var database: URL {
        let found = FileManager.default.fileExists(atPath: databaseInVault.path)
        let mounted = mountedNow()
        if found, mounted { return databaseInVault }
        if plainIsStillTheIndex() { return Paths.plainDatabase }
        let noImage = (try? isAbsent(image)) ?? false
        if noImage || mounted { return Paths.plainDatabase }
        // 🛑 A file at this path without the volume is not the index. It is a
        // plain file in the bare folder, so name one that is not there.
        return found ? mountPoint.appendingPathComponent("vault-is-not-open.db") : databaseInVault
    }

    /// Present from the moment the app starts to make a NEW vault until the
    /// empty index is in it. An image with no index and no marker is one whose
    /// index the user deleted, and that must not come back by itself.
    nonisolated static var unfinished: URL {
        Paths.supportDirectory.appendingPathComponent("index.creating")
    }

    // MARK: - state

    func read() {
        do {
            if try Self.isAbsent(Self.image) {
                state = .absent
            } else {
                state = Self.mountedNow() ? .mounted : .locked
            }
        } catch {
            state = .failed("\(error)")
        }
    }

    /// True only when it is CERTAIN that nothing has this name.
    ///
    /// 🛑 NOT `FileManager.fileExists`. It answers false for a symlink to a
    /// drive that is not plugged in, and for a folder it may not read. Both
    /// mean "there may well be an index", and making a new one there hides the
    /// real one. So: `lstat`, which looks at the link itself, and ENOENT only.
    ///
    /// ⚠️ A missing PARENT is ENOENT too. `whileLocked` makes a file in the
    /// support folder first, so that folder is there by the time this counts.
    nonisolated static func isAbsent(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return false }
        let code = errno
        if code == ENOENT { return true }
        throw Failure("cannot tell whether \(url.lastPathComponent) exists: "
                      + String(cString: strerror(code)))
    }

    /// ⚠️ Ask the filesystem, not `hdiutil info`. A stale mount record outlives
    /// the mount.
    ///
    /// 🛑 A DIFFERENT DEVICE, not "a folder with something in it". Anything
    /// written to the bare mount point while the image was detached made the
    /// folder look mounted, and the index then lived there in plain text.
    nonisolated static func mountedNow() -> Bool {
        var volume = stat(), folder = stat()
        guard stat(mountPoint.path, &volume) == 0,
              stat(Paths.supportDirectory.path, &folder) == 0 else { return false }
        return volume.st_dev != folder.st_dev
    }

    // MARK: - the key

    /// 🛑 NEVER on a command line. `hdiutil ... -passphrase <secret>` puts the
    /// key in `ps` output for every process on the machine. Everything here
    /// pipes it through stdin instead, and the Keychain item is written with
    /// `SecItemAdd` rather than the `security` tool for the same reason.
    ///
    /// 🛑 A KEY THAT EXISTS IS USED, NEVER REPLACED. It may open an image this
    /// Mac cannot see right now, or be left from a creation that failed. Both
    /// are served by making the new image with the same key.
    nonisolated private static func keyForNewImage() throws -> String {
        if let existing = try Paths.vaultKey.read() { return existing }
        let key = newKey()
        try Paths.vaultKey.add(key)
        return key
    }

    /// Deleting the key is the revocation path. The image stays and is inert.
    nonisolated static func destroyKey() { Paths.vaultKey.delete() }

    nonisolated static func newKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: - hdiutil

    /// Run `hdiutil` with the key on STDIN.
    ///
    /// ⚠️ NO `-quiet` on the calls that must work. It silences stderr too, and
    /// the log then said "hdiutil attach failed: " and stopped.
    nonisolated static func hdiutil(_ arguments: [String], key: String?,
                                            timeout: TimeInterval = Paths.hdiutilTimeout) throws {
        let result = Child.run(Paths.hdiutil, arguments, timeout: timeout,
                               input: key.map { Data($0.utf8) })
        guard !result.ok else { return }
        let name = "hdiutil \(arguments.first ?? "")"
        if result.timedOut {
            throw Failure("\(name) did not finish in \(Int(timeout)) seconds")
        }
        // ⚠️ macOS 27.3 puts a deprecation WARNING above the real error.
        let said = result.err.split(separator: "\n").filter { !$0.contains("WARNING:") }
        throw Failure(said.isEmpty ? "\(name) failed: exit \(result.status)"
                                   : said.joined(separator: " · "))
    }

    /// Create the image. ⚠️ A sparse bundle only uses what it holds, so the
    /// size below is a ceiling, not an allocation.
    ///
    /// 🛑 UNDER ANOTHER NAME, then renamed. A creation that is stopped half way
    /// leaves something that is not an image, and under the real name it would
    /// be taken for the user's vault at every launch after that.
    nonisolated static func create(gigabytes: Int = 40) throws {
        guard try isAbsent(image) else {
            throw Failure("there is an encrypted image already; it was not replaced")
        }
        try stopIfQuitting()
        let key = try keyForNewImage()
        let half = newImage
        try? FileManager.default.removeItem(at: half)
        try hdiutil(["create",
                     "-size", "\(gigabytes)g",
                     "-type", "SPARSEBUNDLE",
                     "-fs", "APFS",
                     "-volname", volumeName,
                     "-encryption", "AES-256",
                     "-stdinpass",
                     half.path], key: key)
        // RENAME_EXCL: never over something that appeared in the meantime.
        guard renamex_np(half.path, image.path, UInt32(RENAME_EXCL)) == 0 else {
            throw Failure("cannot name the new image: " + String(cString: strerror(errno)))
        }
    }

    nonisolated static func mount() throws {
        try stopIfQuitting()
        guard let key = try Paths.vaultKey.read() else {
            // 🛑 "Delete the Index" deletes the plain file too, so it is no
            // advice while that one is there.
            let plain = Paths.plainDatabase
            throw Failure("the vault key is gone from the Keychain. The index "
                          + "in the vault cannot be opened, which is what deleting "
                          + "the key is for. " + (try isAbsent(plain)
                          ? "To start again, use \u{201c}Delete the Index\u{2026}\u{201d}."
                          : "An index that is NOT encrypted is still at \(plain.path)."))
        }
        try FileManager.default.createDirectory(at: mountPoint,
                                                withIntermediateDirectories: true)
        try hdiutil(["attach", image.path,
                     "-stdinpass",
                     "-nobrowse",
                     "-mountpoint", mountPoint.path], key: key)
    }

    /// Give back the space a sparse bundle is holding but not using.
    ///
    /// ⚠️ A sparse bundle GROWS AND NEVER SHRINKS on its own. After the move it
    /// held 1.9 GB for an 812 MB database, because the copy allocated bands
    /// that the delete then freed inside the volume and not outside it.
    /// `hdiutil compact` needs the image DETACHED, so this runs at quit.
    nonisolated static func compact() {
        guard FileManager.default.fileExists(atPath: image.path),
              let key = try? Paths.vaultKey.read() else { return }
        // 🛑 NO TIMEOUT. This one rewrites an image that holds the index, and a
        // stop in the middle could damage it.
        try? hdiutil(["compact", image.path, "-stdinpass", "-quiet"], key: key,
                     timeout: .infinity)
    }

    /// Returns what `hdiutil` said when it failed.
    @discardableResult
    nonisolated static func unmount(timeout: TimeInterval = Paths.unmountTimeout) -> String? {
        // ⚠️ Best effort. A busy volume refuses, and forcing it while an ingest
        // is writing would corrupt the index.
        do {
            try hdiutil(["detach", mountPoint.path], key: nil, timeout: timeout)
            return nil
        } catch { return "\(error)" }
    }

    /// Close the vault because the app quits. False when it is still open.
    /// Stop the search endpoint before this.
    ///
    /// 🛑 THE CHILDREN FIRST. An ingest outlives the app, and with the index
    /// open in it every detach fails. The volume then stayed mounted, and
    /// readable, with no app to close it.
    ///
    /// ⚠️ A child needs a moment to end, up to five seconds if it ignores
    /// SIGTERM, so one try is not enough. NEVER `-force`: see `unmount`.
    ///
    /// 🛑 UNDER `vault.lock`, because the launch can still be opening the vault.
    /// `hdiutil attach` also outlives the app, and mounted the vault after a
    /// quit that had found nothing to close.
    ///
    /// ⚠️ THE MAIN THREAD WAITS HERE, so nothing in it may need the main actor.
    /// The wait for the lock is part of `quitPatience`. The last try starts
    /// before that is over and ends at most `quitUnmountTimeout` and
    /// `Child.run`'s ten seconds later.
    @MainActor static func closeForQuit(_ indexer: Indexer) -> Bool {
        indexer.halt {}
        quitting.withLock { $0 = true }
        let deadline = Date().addingTimeInterval(Paths.quitPatience)
        var problem: String?
        do {
            try whileLocked(wait: Paths.quitPatience, log: { _ in }) { problem = closeVault(by: deadline) }
        } catch is Busy {
            problem = "the vault can be open at \(mountPoint.path), because AppleTools was "
                + "still opening it or deleting it"
        } catch {
            // No lock to be had. The vault must close all the same.
            problem = closeVault(by: deadline)
        }
        guard let problem else { return true }
        writeLog("the app quit, and \(problem). Other programs of this user can read the "
                 + "index until the vault closes. The next quit tries again.")
        return false
    }

    /// Set once, by the quit. No `mount` starts after it.
    nonisolated static let quitting = OSAllocatedUnfairLock(initialState: false)

    /// Before each slow step of the launch, which has the lock that the quit
    /// waits for. ⚠️ Only where a failure is safe already.
    nonisolated static func stopIfQuitting() throws {
        if quitting.withLock({ $0 }) { throw Failure("AppleTools is quitting") }
    }

    /// Returns why the vault is not closed.
    nonisolated private static func closeVault(by deadline: Date) -> String? {
        while mountedNow() {
            let said = unmount(timeout: Paths.quitUnmountTimeout)
            guard mountedNow() else {
                // ⚠️ The volume can go and the image stay attached, unlocked.
                return said.map {
                    "the volume is closed, but the image can still be attached: \($0)"
                }
            }
            guard Date().addingTimeInterval(0.5) < deadline else {
                return "the vault is still open at \(mountPoint.path), because it did not "
                    + "close: \(said ?? "no error")"
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return nil
    }

    /// For what no window shows, or shows only until the next launch.
    nonisolated static func writeLog(_ line: String) {
        let note = "\(Date()): \(line)\n"
        let path = Paths.logDirectory.appendingPathComponent("vault.log")
        if let handle = try? FileHandle(forWritingTo: path) {
            handle.seekToEndOfFile()
            handle.write(note.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? note.write(to: path, atomically: true, encoding: .utf8)
        }
    }

    /// Delete the index, the image and the key. Call it when no ingest runs.
    ///
    /// 🛑 THE KEY FIRST, and it goes even if the rest fails: without it the
    /// image is unreadable from the next detach on, and so is every backup.
    ///
    /// 🛑 A MOUNTED IMAGE IS NOT DELETED. Its files would go while a process
    /// still reads and writes them, and it would stay mounted with no file.
    ///
    /// 🛑 UNDER `vault.lock`, like the launch: another copy of the app could move
    /// an index in, or make a new vault, while this one deletes. It waits for
    /// `wait` seconds and then says what is left.
    nonisolated static func erase(wait: TimeInterval = 30, patience: TimeInterval = 10,
                                  log: (String) -> Void = { _ in }) throws {
        destroyKey()
        var entered = false
        do {
            try whileLocked(wait: wait, log: log) {
                entered = true
                // The window still shows the wait.
                log("deleting the index…")
                // The copy that had the lock can have made a new key.
                destroyKey()
                try eraseFiles(patience: patience)
            }
        } catch where !entered {
            // ⚠️ Not "the key is deleted": a copy that makes a vault adds a new one.
            throw Failure("\(error). The old key is deleted, but the files of the index "
                          + "are still there"
                          + (error is Busy ? ", and the other copy can have made a new key. " : ". ")
                          + "Quit every copy of AppleTools, open it, and use "
                          + "\u{201c}Delete the Index\u{2026}\u{201d} again.")
        }
    }

    nonisolated private static func eraseFiles(patience: TimeInterval) throws {
        // ⚠️ The search endpoint was only just told to stop.
        let deadline = Date().addingTimeInterval(patience)
        while mountedNow() {
            let said = unmount()
            guard mountedNow() else { break }
            guard Date() < deadline else {
                throw Failure("the key is deleted, but the vault did not close, so its files "
                              + "are still there: \(said ?? "no error"). Quit AppleTools, open "
                              + "it, and use \u{201c}Delete the Index\u{2026}\u{201d} again.")
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        let plain = Paths.plainDatabase.path
        // 🛑 THE PLAIN FILES FIRST. A file that cannot be deleted ends this, and
        // the images are inert without the key.
        for path in [plain, plain + "-wal", plain + "-shm", plain + "-journal",
                     image.path, newImage.path, unfinished.path, moving.path]
        where try !isAbsent(URL(fileURLWithPath: path)) {
            try FileManager.default.removeItem(atPath: path)
        }
    }
}

// MARK: - opening it at launch

extension Vault {
    struct Launch {
        /// Why there is no index to use, for the window. 🛑 Nothing may be
        /// indexed while this is set, and nothing may be put in its place.
        var failure: String?
        /// There is an index to use, and an unencrypted one is still there.
        var notice: String?
        var usable: Bool { failure == nil }
    }

    /// Everything the launch does to the vault: mount it, move an index from
    /// before the vault into it, or make it on a Mac that has no index.
    ///
    /// ⚠️ A MOVE THAT FAILS IS NOT A FAILED LAUNCH. The plain index stays in
    /// use, the window says why, and the next launch tries again.
    nonisolated static func prepare(wait: TimeInterval = 120,
                                    log: @escaping (String) -> Void) -> Launch {
        var notice: String?
        do {
            try whileLocked(wait: wait, log: log) {
                notice = try openAndMove(log: log)
                do { try createIndexIfNeeded(log: log) } catch {
                    throw Failure("cannot create the index: \(error). The next launch tries again.")
                }
                try checkThereIsAnIndex()
            }
            return Launch(failure: nil, notice: notice)
        } catch {
            return Launch(failure: "\(error)".hasSuffix(".") ? "\(error)" : "\(error).")
        }
    }

    /// Mount the image if there is one, and move an old index in. Returns why
    /// that index is still outside, and throws when nothing may be used.
    nonisolated private static func openAndMove(log: (String) -> Void) throws -> String? {
        do {
            if try !isAbsent(image), !mountedNow() {
                do { try mount() } catch {
                    guard plainIsStillTheIndex() else { throw NotOpen(reason: error) }
                    throw error
                }
            }
            try moveOldIndex(log: log)
            return nil
        } catch let failure as NotOpen {
            throw failure.reason
        } catch {
            guard try !isAbsent(Paths.plainDatabase) else { throw error }
            // The move closed the vault, and its index is not the plain one.
            if try !isAbsent(image), !mountedNow(), !plainIsStillTheIndex() {
                throw try Paths.vaultKey.read() == nil ? error : stillClosed("\(error)")
            }
            let reason = "\(error)"
            return "An index that is NOT encrypted is still at \(Paths.plainDatabase.path). "
                + "It could not move into the vault: \(reason)"
                + (reason.hasSuffix(".") ? "" : ".") + " The next launch tries again."
        }
    }

    private struct NotOpen: Error { let reason: Error }

    nonisolated private static func stillClosed(_ reason: String) -> Failure {
        Failure("the vault did not open again: \(reason)" + (reason.hasSuffix(".") ? "" : ".")
                + " Nothing is lost. The next launch tries again.")
    }

    /// Somebody else had `vault.lock` for the whole wait.
    private struct Busy: Error, CustomStringConvertible {
        let description = "another copy of AppleTools is still opening the index"
    }

    /// 🛑 ONE COPY OF THE APP AT A TIME. Two copies at once both found no index
    /// and both made one. Everything `prepare` looks at, it looks at after it
    /// has this lock.
    nonisolated private static func whileLocked(wait: TimeInterval,
                                                log: (String) -> Void,
                                                _ body: () throws -> Void) throws {
        let path = Paths.supportDirectory.appendingPathComponent("vault.lock").path
        let lock = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            throw Failure("cannot use \(Paths.supportDirectory.path): "
                          + String(cString: strerror(errno)))
        }
        defer { close(lock) }
        let deadline = Date().addingTimeInterval(wait)
        var told = false
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else {
                throw Failure("cannot lock \(path): " + String(cString: strerror(errno)))
            }
            guard Date() < deadline else {
                throw Busy()
            }
            if !told { log("waiting for another copy of AppleTools…"); told = true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        try body()
    }

    /// Say why the path the indexer gets, `database`, is not a real index.
    nonisolated private static func checkThereIsAnIndex() throws {
        let database = Self.database
        if FileManager.default.fileExists(atPath: database.path) {
            guard database == databaseInVault, try !isAbsent(unfinished) else { return }
            throw Failure("the index in the vault is not finished")
        }
        if try !isAbsent(database) {
            throw Failure("\(database.path) is a link to a file that is not there")
        }
        // 🛑 "DELETED" ONLY WHEN THE OPEN VAULT SHOWS IT. The text sends the user
        // to a button that deletes everything there is.
        guard mountedNow() else { throw stillClosed("it is not mounted") }
        let copies = try FileManager.default.contentsOfDirectory(atPath: mountPoint.path)
            .filter { $0.hasPrefix("lab-index.db.old-") || $0.hasPrefix("lab-index.db.incoming") }
        guard copies.isEmpty else {
            throw Failure("the vault has no index, but it has a copy of one: "
                          + copies.sorted().joined(separator: ", "))
        }
        // The user deleted the index from a terminal, and only the user brings
        // it back: this app would index everything again at once.
        throw Failure("the index was deleted from the vault. To start a new one, "
                      + "use \u{201c}Delete the Index\u{2026}\u{201d}, then quit "
                      + "AppleTools and open it again.")
    }

    /// Make an empty index on a Mac that has none.
    ///
    /// 🛑 A NEW MAC HAS NO INDEX, AND NOTHING ELSE MAKES ONE. The indexer runs
    /// only `index.py ingest`, which refuses a missing database. On a first
    /// install every source failed every cycle with "no index at ….
    /// Run: ./index.py init", an instruction for a source checkout.
    ///
    /// 🛑 IT IS MADE INSIDE THE VAULT, never in plain text. A plaintext one is
    /// an ordinary index to the next ingest, which fills it with every email
    /// outside the encryption.
    ///
    /// ⚠️ ONLY WHEN THERE IS CERTAINLY NO VAULT, or to finish one this function
    /// started. `index.py init` changes nothing that is already there, so a
    /// second run after a crash is safe.
    ///
    /// ⚠️ THIS RUNS AGAIN AFTER "DELETE THE INDEX", and that is right. The new
    /// vault is empty and has a new key, so copies of the old one stay
    /// unreadable. The delete also turned automatic indexing off, so nothing is
    /// read until the user asks, and then there is an index to read into.
    nonisolated private static func createIndexIfNeeded(log: (String) -> Void) throws {
        // An old index that could not move is still the index.
        guard try isAbsent(Paths.plainDatabase) else { return }
        let noImage = try isAbsent(image)
        if !noImage {
            guard mountedNow(), try !isAbsent(unfinished) else { return }
        }
        guard let script = Paths.indexScript else {
            throw Failure("no index.py found")
        }
        log("creating the index…")
        if noImage {
            guard FileManager.default.createFile(atPath: unfinished.path, contents: nil) else {
                throw Failure("cannot write to \(Paths.supportDirectory.path)")
            }
            try create()
            try mount()
        }
        guard mountedNow() else { throw Failure("the encrypted image did not mount") }
        let result = Child.run(Paths.python,
                               [script.path, "--db", databaseInVault.path, "init"],
                               timeout: Paths.initTimeout)
        guard result.ok else {
            let detail = result.timedOut
                ? "index.py did not finish in \(Int(Paths.initTimeout)) seconds"
                : result.err.split(separator: "\n").last.map(String.init)
                    ?? "exit \(result.status)"
            throw Failure(detail)
        }
        try FileManager.default.removeItem(at: unfinished)
    }
}

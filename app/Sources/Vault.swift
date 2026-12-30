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
// limited to the time the app is running rather than forever. It is an
// improvement and it is not a solution. Anything stronger needs the readers
// themselves to hold a key, which is the SQLCipher work above.

import Foundation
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
    /// Where the index lives once the vault holds it.
    nonisolated static var databaseInVault: URL {
        mountPoint.appendingPathComponent("lab-index.db")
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
    @discardableResult
    nonisolated private static func hdiutil(_ arguments: [String], key: String?) throws -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        task.arguments = arguments
        let input = Pipe(), out = Pipe(), err = Pipe()
        task.standardInput = input
        task.standardOutput = out
        task.standardError = err
        try task.run()
        if let key {
            input.fileHandleForWriting.write(key.data(using: .utf8)!)
        }
        input.fileHandleForWriting.closeFile()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            // ⚠️ NO `-quiet` on the calls that must work. It silences stderr
            // too, and the log then said "hdiutil attach failed: " and stopped.
            let said = (String(data: stderr, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure("hdiutil \(arguments.first ?? "") failed: "
                          + (said.isEmpty ? "exit \(task.terminationStatus)" : said))
        }
        return String(data: stdout, encoding: .utf8) ?? ""
    }

    /// Create the image. ⚠️ A sparse bundle only uses what it holds, so the
    /// size below is a ceiling, not an allocation.
    nonisolated static func create(gigabytes: Int = 40) throws {
        guard try isAbsent(image) else {
            throw Failure("there is an encrypted image already; it was not replaced")
        }
        let key = try keyForNewImage()
        try hdiutil(["create",
                     "-size", "\(gigabytes)g",
                     "-type", "SPARSEBUNDLE",
                     "-fs", "APFS",
                     "-volname", volumeName,
                     "-encryption", "AES-256",
                     "-stdinpass",
                     image.path], key: key)
    }

    nonisolated static func mount() throws {
        guard let key = try Paths.vaultKey.read() else {
            throw Failure("the vault key is gone from the Keychain. The index "
                          + "cannot be opened, which is what deleting the key "
                          + "is for. To start again, use \u{201c}Delete the "
                          + "Index\u{2026}\u{201d}.")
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
        _ = try? hdiutil(["compact", image.path, "-stdinpass", "-quiet"], key: key)
    }

    nonisolated static func unmount() {
        // ⚠️ Best effort. A busy volume refuses, and forcing it while an ingest
        // is writing would corrupt the index.
        _ = try? hdiutil(["detach", mountPoint.path, "-quiet"], key: nil)
    }
}

// MARK: - opening it at launch

extension Vault {
    struct Launch {
        /// What went wrong, for the window. The index may still be usable.
        var failure: String?
        /// False when there is nothing to index into. 🛑 Then nothing may be
        /// indexed, and nothing may be put in its place.
        var usable: Bool
    }

    /// Everything the launch does to the vault: mount it, or make it on a Mac
    /// that has no index.
    ///
    /// 🛑 A PLAINTEXT INDEX IS LEFT ALONE, and stays in use. It is from before
    /// the vault or from a terminal. Moving it in ends with deleting a file
    /// full of the user's mail, so it is not something a launch does by itself.
    nonisolated static func prepare(wait: TimeInterval = 120,
                                    log: @escaping (String) -> Void) -> Launch {
        var failure: String?
        do {
            try whileLocked(wait: wait, log: log) {
                if try !isAbsent(image), !mountedNow() { try mount() }
                try createIndexIfNeeded(log: log)
            }
        } catch {
            // One sentence, because the window puts another one after it.
            failure = "\(error)".hasSuffix(".") ? "\(error)" : "\(error)."
        }
        let usable = indexIsUsable()
        if !usable, failure == nil {
            // The user deleted the index from a terminal, and only the user
            // brings it back: this app would index everything again at once.
            failure = "the index was deleted from the vault. To start a new "
                + "one, use \u{201c}Delete the Index\u{2026}\u{201d}."
        }
        return Launch(failure: failure, usable: usable)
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
            guard Date() < deadline else {
                throw Failure("another copy of AppleTools is still opening the index")
            }
            if !told { log("waiting for another copy of AppleTools…"); told = true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        try body()
    }

    /// Whether the path the indexer gets, `Paths.database`, is a real index.
    nonisolated private static func indexIsUsable() -> Bool {
        let database = Paths.database
        guard FileManager.default.fileExists(atPath: database.path) else { return false }
        guard database == databaseInVault else { return true }
        return mountedNow() && ((try? isAbsent(unfinished)) ?? false)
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
        let noImage = try isAbsent(image)
        let noPlain = try isAbsent(Paths.plainDatabase)
        if noImage {
            guard noPlain else { return }
        } else {
            guard mountedNow(), try !isAbsent(unfinished) else { return }
            if try isAbsent(databaseInVault), !noPlain { return }
        }
        guard let script = Paths.indexScript else {
            throw Failure("cannot create the index: no index.py found")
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
            throw Failure("cannot create the index: \(detail)")
        }
        try FileManager.default.removeItem(at: unfinished)
    }
}

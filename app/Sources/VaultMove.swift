// Moving an index from before the vault into the vault.
//
// An install that ran only the CLI, or an older app, has a plain
// `lab-index.db`: every email, not encrypted. The launch moves it in.
//
// 🛑 THE MOVE ENDS WITH DELETING THAT FILE, and one rule decides when it may:
// IN THIS RUN, a copy was read back out of the vault, byte for byte the same,
// after the vault was closed, flushed, and opened again with the stored key.
// Nothing less counts. A path can name the bare folder under the mount point, a
// mounted image can have lost its key, and a record on the disk can be wrong.
//
// ⚠️ It cannot reach a backup. Time Machine keeps the copies it already made.

import Foundation
import SQLite3

extension Vault {
    /// How far a move got. Absent when none is under way.
    ///
    ///     moving   the plain file is the index
    ///     done     the vault holds it; at most the delete is left
    ///
    /// 🛑 It says which file to USE. It is never a reason to delete one.
    nonisolated static var moving: URL {
        Paths.supportDirectory.appendingPathComponent("index.moving")
    }

    /// The copy, until it is proven.
    nonisolated private static var incoming: URL {
        mountPoint.appendingPathComponent("lab-index.db.incoming")
    }

    nonisolated private static func progress() -> String {
        (try? String(contentsOf: moving, encoding: .utf8)) ?? ""
    }

    nonisolated private static func record(_ word: String) throws {
        try Data(word.utf8).write(to: moving, options: .atomic)
        try flush(moving.path)
        try flush(Paths.supportDirectory.path)
    }

    /// True when a move has started and the plain file is still the index, so
    /// it may be used although there is an image.
    nonisolated static func plainIsStillTheIndex() -> Bool {
        progress() == "moving" && !((try? isAbsent(Paths.plainDatabase)) ?? true)
    }

    nonisolated private static let sidecars = ["-wal", "-shm", "-journal"]

    nonisolated private static func remove(_ path: String) throws {
        guard unlink(path) == 0 || errno == ENOENT else {
            throw Failure("cannot delete \(path): " + String(cString: strerror(errno)))
        }
    }

    /// The database first. What is left after a crash is then a log without a
    /// database, which the next launch deletes.
    nonisolated private static func removeDatabase(_ url: URL) throws {
        for suffix in [""] + sidecars { try remove(url.path + suffix) }
    }

    // MARK: - the move

    /// Move the plain index into the vault. `prepare` holds `vault.lock` and has
    /// mounted the image, if there is one.
    ///
    ///  1. Take the ingest lock, then lock the database against everybody.
    ///  2. Make and mount the image if there is none. Look what is in the vault.
    ///  3. Write `moving`. Copy the file into the vault under a temporary name.
    ///  4. Close the vault, flush the image, open it again with the stored key.
    ///  5. Read the copy: every byte, `integrity_check`, the rows per table.
    ///  6. Give the copy its real name, flush, write `done`.
    ///  7. Delete the plain file, then the record of the move.
    ///
    /// An error before 6 deletes the copy and leaves the plain file in use. A
    /// launch that finds the plain file and its exact copy starts again at 4.
    ///
    /// ⚠️ WHEN THE VAULT HAS AN INDEX ALREADY, that one stays the index. The
    /// plain one can hold records the other does not, so it is not simply
    /// deleted: it moves in beside it, as `lab-index.db.old-<time>`.
    nonisolated static func moveOldIndex(log: (String) -> Void) throws {
        let plain = Paths.plainDatabase
        if mountedNow() { try nameLostCopy() }
        guard try !isAbsent(plain) else {
            if mountedNow(), try !isAbsent(databaseInVault) { try removeDatabase(plain) }
            return try remove(moving.path)
        }
        var info = stat()
        // ⚠️ Deleting a link leaves the unencrypted file it points to.
        guard lstat(plain.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else {
            throw Failure("\(plain.path) is a link, or has a second name")
        }

        // 1.
        let ingest = open(plain.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard ingest >= 0 else {
            throw Failure("cannot open the ingest lock: " + String(cString: strerror(errno)))
        }
        defer { close(ingest) }
        guard flock(ingest, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure("an indexing run uses it")
        }
        // `index.py` shows this to a run that finds the lock taken.
        let holder = "the move into the vault, pid \(getpid())\n"
        ftruncate(ingest, 0)
        _ = holder.withCString { pwrite(ingest, $0, strlen($0), 0) }

        log("preparing the old index for the vault…")
        // 🛑 Closing a descriptor of a file drops all of this process's POSIX
        // locks on it, and SQLite may hold its locks that way. (The SQLite of
        // macOS 27.3 kept its lock when this was tried.) So this one opens
        // before the database does and closes after it: `defer` runs in reverse.
        let from = open(plain.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard from >= 0 else {
            throw Failure("cannot read it: " + String(cString: strerror(errno)))
        }
        defer { close(from) }
        let source = try Database(plain)
        defer { source.close() }
        try source.lockForMove()
        let rows = try source.rowsPerTable()
        guard fstat(from, &info) == 0 else { throw Failure("cannot read it") }

        // 2.
        if try isAbsent(image) {
            // Its image was deleted under it. What is in there can still be read
            // until it is detached, so leave it.
            guard !mountedNow() else {
                throw Failure("the vault is open, but its image is gone")
            }
            try checkSpace(for: Int64(info.st_size))
            try record("moving")
            log("creating the encrypted image…")
            try create()
        }
        if !mountedNow() { try mount() }

        // 3.
        var placed = false
        // The plain file is there, and locked, for as long as this can run.
        defer { if !placed, mountedNow() { try? removeDatabase(incoming) } }
        let (beside, earlier): (Bool, String?) = try holdingVault { volume in
            let beside = try vaultHasIndex()
            if beside, let earlier = try exactCopy(of: from, in: volume) { return (true, earlier) }
            // 🛑 `moving` lets the plain file be used when the vault does not
            // open. With a real index in the vault that would hide it.
            if beside { try remove(moving.path) } else { try record("moving") }
            try removeDatabase(incoming)
            try checkSpace(for: Int64(info.st_size))
            // `reopen` asks again. Here it saves a copy that could not be used.
            try checkKey()
            log("moving \(rows["record"] ?? 0) records into the encrypted vault…")
            let to = openat(volume, incoming.lastPathComponent,
                            O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
            guard to >= 0 else {
                throw Failure("cannot write to the vault: " + String(cString: strerror(errno)))
            }
            defer { close(to) }
            guard fcopyfile(from, to, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
                  fcntl(to, F_FULLFSYNC) == 0 else {
                throw Failure("the copy failed: " + String(cString: strerror(errno)))
            }
            return (beside, nil)
        }

        // 4.
        log("opening the vault again…")
        try reopen()

        try holdingVault { volume in
            // 5.
            log("checking the copy…")
            let found = earlier ?? incoming.lastPathComponent
            let copy = openat(volume, found, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard copy >= 0 else { throw Failure("the copy is not in the vault") }
            defer { close(copy) }
            guard try sameBytes(from, copy) else { throw Failure("the copy is not the same") }
            let opened = try Database(mountPoint.appendingPathComponent(found))
            defer { opened.close() }
            try opened.checkIntegrity()
            guard try opened.rowsPerTable() == rows else {
                throw Failure("the copy has other rows")
            }
            opened.close()

            // Somebody ran `apple-index forget` meanwhile. It must not come back.
            var now = stat()
            guard lstat(plain.path, &now) == 0, now.st_ino == info.st_ino else {
                throw Failure("the old index was deleted during the move")
            }

            // 6.
            log("putting the index in its place…")
            var name = found
            if earlier == nil {
                guard try vaultHasIndex() == beside else {
                    throw Failure("the vault changed during the move")
                }
                name = try nameCopy(in: volume)
            }
            placed = true
            try flushVault(volume)
            var arrived = stat(), copied = stat()
            guard lstat(mountPoint.appendingPathComponent(name).path, &arrived) == 0,
                  fstat(copy, &copied) == 0, arrived.st_dev == copied.st_dev,
                  arrived.st_ino == copied.st_ino else {
                throw Failure("the vault went away during the move")
            }
            try record("done")

            // 7.
            log("deleting the unencrypted index…")
            try removeDatabase(plain)
            // A new vault that an earlier launch could not finish is finished now.
            if name == databaseInVault.lastPathComponent { try remove(unfinished.path) }
            try remove(moving.path)
        }
    }

    // MARK: - its steps

    /// Do something with the volume held open.
    ///
    /// 🛑 EVERY DECISION ABOUT WHAT IS IN THE VAULT IS MADE IN HERE. Another
    /// program, or an older copy of the app that quits, can detach the image, and
    /// the same paths then name an ordinary, empty folder. A volume with an open
    /// folder stays.
    nonisolated private static func holdingVault<T>(_ body: (Int32) throws -> T) throws -> T {
        let volume = open(mountPoint.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard volume >= 0 else { throw Failure("the encrypted image is not mounted") }
        defer { close(volume) }
        var vault = stat(), support = stat()
        guard fstat(volume, &vault) == 0, stat(Paths.supportDirectory.path, &support) == 0,
              vault.st_dev != support.st_dev else {
            throw Failure("the encrypted image is not mounted")
        }
        return try body(volume)
    }

    /// Give `incoming` its real name, which must be free. Returns the name.
    nonisolated private static func nameCopy(in volume: Int32) throws -> String {
        var name = databaseInVault.lastPathComponent
        if try isAbsent(databaseInVault) {
            // 🛑 A log that is left from another database would be played into
            // this one. 🛑 And with a database beside it, it is not left over.
            for suffix in sidecars { try remove(databaseInVault.path + suffix) }
        } else {
            name += ".old-\(Int(Date().timeIntervalSince1970))"
        }
        guard renameatx_np(volume, incoming.lastPathComponent, volume, name,
                           UInt32(RENAME_EXCL)) == 0 else {
            throw Failure("cannot name the copy: " + String(cString: strerror(errno)))
        }
        return name
    }

    /// `done` and still a temporary name: the power went, and the disk kept the
    /// delete of the plain file but not the name of the copy. It can be the only
    /// index there is.
    nonisolated private static func nameLostCopy() throws {
        guard progress() == "done" else { return }
        try holdingVault { volume in
            guard try !isAbsent(incoming) else { return }
            do {
                let copy = try Database(incoming)
                defer { copy.close() }
                try copy.checkIntegrity()
            } catch {
                // With the plain file still there, the move makes a new copy.
                guard try isAbsent(Paths.plainDatabase) else { return }
                throw error
            }
            _ = try nameCopy(in: volume)
            try flushVault(volume)
        }
    }

    /// Whether the vault has an index with something in it. An empty one is
    /// removed: it is what a launch makes, and the old index takes its place.
    nonisolated private static func vaultHasIndex() throws -> Bool {
        guard try !isAbsent(databaseInVault) else { return false }
        let inside = try Database(databaseInVault)
        defer { inside.close() }
        func isEmpty() throws -> Bool {
            // Half an index, when its creation did not finish.
            if try inside.number("SELECT COUNT(*) FROM sqlite_master WHERE name = 'record'") == 0,
               try !isAbsent(unfinished) { return true }
            return try inside.number("SELECT COUNT(*) FROM record") == 0
        }
        guard try isEmpty() else { return true }
        // 🛑 Somebody can be filling it. This is refused while they have it open,
        // and it puts what they wrote into the file.
        try inside.lockForMove()
        guard try isEmpty() else { return true }
        try remove(databaseInVault.path)
        return false
    }

    /// The name of a file in the vault that is this one, from a launch that was
    /// stopped before the delete.
    nonisolated private static func exactCopy(of file: Int32, in volume: Int32) throws -> String? {
        let index = databaseInVault.lastPathComponent
        let names = try FileManager.default.contentsOfDirectory(atPath: mountPoint.path)
        for name in names.sorted() where name == index || name.hasPrefix(index + ".old-") {
            // With a log beside it, the file is not all of it.
            guard !sidecars.contains(where: { names.contains(name + $0) || name.hasSuffix($0) })
            else { continue }
            let other = openat(volume, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard other >= 0 else { continue }
            defer { close(other) }
            if try sameBytes(file, other) { return name }
        }
        return nil
    }

    // MARK: - down to the disk

    /// Close the vault and open it again: the proof that this image, on the
    /// disk, opens with the key that is stored now.
    ///
    /// 🛑 ASK FOR THE KEY FIRST. An image that is open and lost its key can be
    /// read until it is detached, and never again.
    nonisolated private static func reopen() throws {
        try checkKey()
        let closed = Result { try detach(); try flushImage() }
        // Whatever that said, the index in the vault is needed.
        let deadline = Date().addingTimeInterval(5)
        while !mountedNow() {
            let tried = Result { try mount() }
            // ⚠️ Ask the filesystem also after a success.
            if mountedNow() { break }
            guard Date() < deadline, !quitting.withLock({ $0 }) else {
                try tried.get()
                throw Failure("hdiutil attached the image, but the volume is not there")
            }
            Thread.sleep(forTimeInterval: 1)
        }
        try closed.get()
    }

    /// ⚠️ `hdiutil` checks the key before it finds that a mounted image is busy
    /// (measured on macOS 27.3), so "busy" means that the key is right. Any other
    /// answer stops the move.
    nonisolated private static func checkKey() throws {
        try stopIfQuitting()
        guard let key = try Paths.vaultKey.read() else {
            throw Failure("the vault key is gone from the Keychain")
        }
        do { try hdiutil(["imageinfo", "-format", "-stdinpass", image.path], key: key) } catch {
            guard "\(error)".contains("Resource temporarily unavailable") else {
                throw Failure("the vault key does not open the image: \(error)")
            }
        }
    }

    /// `unmount`, for a caller that must know. Spotlight can hold a new volume
    /// for a moment.
    ///
    /// ⚠️ An error with the volume gone is still an error: the image can be
    /// attached without it, and then nothing was closed.
    nonisolated private static func detach() throws {
        guard mountedNow() else { return }
        for attempt in 1...5 {
            do { return try hdiutil(["detach", mountPoint.path], key: nil) } catch {
                guard attempt < 5, mountedNow() else { throw error }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    nonisolated private static func flush(_ path: String, _ how: Int32 = F_FULLFSYNC) throws {
        let file = open(path, O_RDONLY | O_CLOEXEC)
        guard file >= 0 else {
            throw Failure("cannot flush \(path): " + String(cString: strerror(errno)))
        }
        defer { close(file) }
        guard fcntl(file, how) == 0 else {
            throw Failure("cannot flush \(path): " + String(cString: strerror(errno)))
        }
    }

    nonisolated private static func flushVault(_ volume: Int32) throws {
        guard fcntl(volume, F_FULLFSYNC) == 0 else {
            throw Failure("cannot flush the vault: " + String(cString: strerror(errno)))
        }
        try flushImage()
    }

    /// ⚠️ The image is a folder of files, and a flush inside the volume reaches
    /// only the process that writes them. So: each file, then the drive itself.
    nonisolated private static func flushImage() throws {
        let folder = image.resolvingSymlinksInPath().path
        guard let files = FileManager.default.enumerator(atPath: folder) else {
            throw Failure("cannot read the encrypted image")
        }
        for case let name as String in files {
            // A file that went away has nothing to flush.
            if try !isAbsent(URL(fileURLWithPath: folder + "/" + name)) {
                try flush(folder + "/" + name, F_BARRIERFSYNC)
            }
        }
        try flush(folder)
    }

    /// ⚠️ BEFORE the copy. The image grows on the user's disk, and a disk that
    /// runs full under a mounted image damages more than this copy. The image can
    /// be a link to another disk, and `statfs` follows it.
    nonisolated private static func checkSpace(for size: Int64) throws {
        var disk = statfs()
        let place = try isAbsent(image) ? Paths.supportDirectory : image
        guard statfs(place.path, &disk) == 0 else {
            throw Failure("cannot read the free disk space")
        }
        let free = Int64(disk.f_bavail) * Int64(disk.f_bsize)
        let needed = size + size / 10 + 500_000_000
        guard free >= needed else {
            throw Failure("the move needs \(needed / 1_000_000) MB of free disk space, "
                          + "and there are \(free / 1_000_000) MB")
        }
    }

    nonisolated private static func sameBytes(_ one: Int32, _ two: Int32) throws -> Bool {
        let size = 1 << 22
        let a = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        let b = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { a.deallocate(); b.deallocate() }
        /// Fills the buffer, or stops at the end of the file.
        func fill(_ file: Int32, _ buffer: UnsafeMutableRawPointer, _ at: off_t) throws -> Int {
            var have = 0
            while have < size {
                let got = pread(file, buffer + have, size - have, at + off_t(have))
                if got < 0 {
                    throw Failure("cannot compare the copy: " + String(cString: strerror(errno)))
                }
                if got == 0 { break }
                have += got
            }
            return have
        }
        var at: off_t = 0
        while true {
            try stopIfQuitting()
            let count = try fill(one, a, at)
            guard try fill(two, b, at) == count, memcmp(a, b, count) == 0 else { return false }
            if count < size { return true }
            at += off_t(count)
        }
    }

    /// The few questions the move asks SQLite.
    private final class Database {
        private var db: OpaquePointer?
        private let name: String

        /// 🛑 READ-WRITE, also to read. SQLite 3.54 (macOS 27.3) does not open a
        /// database in WAL mode read-only when its `-wal` is not there.
        ///
        /// 🛑 A plain path, not a `file:` URI: an unencoded space in a URI makes
        /// every statement fail with "no such table".
        init(_ url: URL) throws {
            name = url.lastPathComponent
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
                let failure = failure()
                close()
                throw failure
            }
            sqlite3_busy_timeout(db, 5_000)
        }

        deinit { close() }

        func close() { sqlite3_close(db); db = nil }

        private func failure() -> Failure {
            switch sqlite3_errcode(db) {
            case SQLITE_BUSY, SQLITE_LOCKED: return Failure("another program uses \(name)")
            default: return Failure("\(name): " + String(cString: sqlite3_errmsg(db)))
            }
        }

        /// The first column of every row.
        private func column(_ sql: String) throws -> [String] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw failure()
            }
            defer { sqlite3_finalize(statement) }
            var answers: [String] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    answers.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
                case SQLITE_DONE: return answers
                default: throw failure()
                }
            }
        }

        func number(_ sql: String) throws -> Int {
            guard let first = try column(sql).first, let number = Int(first) else {
                throw Failure("\(name) gives no count")
            }
            return number
        }

        /// Put everything into the one file, and keep everybody else out until
        /// `close`.
        ///
        /// 🛑 LEAVING WAL MODE DOES THE FIRST PART. It writes the whole log into
        /// the database and deletes `-wal` and `-shm`, and it is refused while
        /// any other connection is open. `index.py` turns WAL on again.
        func lockForMove() throws {
            _ = try column("PRAGMA journal_mode = DELETE")
            _ = try column("BEGIN EXCLUSIVE")
            // Somebody can come in between the two and turn WAL on.
            guard try column("PRAGMA journal_mode") == ["delete"] else {
                throw Failure("another program uses \(name)")
            }
        }

        func checkIntegrity() throws {
            let said = try column("PRAGMA integrity_check(1)")
            guard said == ["ok"] else {
                throw Failure("\(name) is damaged: \(said.first ?? "no answer")")
            }
        }

        func rowsPerTable() throws -> [String: Int] {
            var rows: [String: Int] = [:]
            for table in try column("SELECT name FROM sqlite_master WHERE type = 'table' "
                                    + "AND sql NOT LIKE 'CREATE VIRTUAL%'") {
                let quoted = table.replacingOccurrences(of: "\"", with: "\"\"")
                rows[table] = try number("SELECT COUNT(*) FROM \"\(quoted)\"")
            }
            return rows
        }
    }
}

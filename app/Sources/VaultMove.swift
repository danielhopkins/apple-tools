// Moving an index from before the vault into the vault.
//
// An install that ran only the CLI, or an older app, has a plain
// `lab-index.db`: every email, not encrypted. The launch moves it in.
//
// 🛑 THE MOVE ENDS WITH DELETING THAT FILE, so everything here serves one rule:
// at every moment there is one complete index, and `Vault.database` names it.
// The order is in `moveOldIndex`. `index.moving` records how far it got, so
// that a launch after a crash knows which of the two files is the real one.
//
// ⚠️ It cannot reach a backup. Time Machine keeps the copies it already made.

import Foundation
import SQLite3

extension Vault {
    /// How far a move got. Absent when none is under way.
    ///
    ///     moving                 the plain file is the index
    ///     copied <file> <stamp>  so it still is; a checked copy is in the vault
    ///     done <file> <stamp>    the vault holds it; only the delete is left
    ///
    /// `<file>` is the copy, `<stamp>` says which plain file it is a copy of.
    nonisolated static var moving: URL {
        Paths.supportDirectory.appendingPathComponent("index.moving")
    }

    nonisolated private static func progress() -> [String] {
        ((try? String(contentsOf: moving, encoding: .utf8)) ?? "")
            .split(separator: " ").map(String.init)
    }

    nonisolated private static func record(_ words: String...) throws {
        try Data(words.joined(separator: " ").utf8).write(to: moving, options: .atomic)
    }

    /// True when a move has started and the plain file is still the index, so
    /// it may be used although there is an image.
    nonisolated static func plainIsStillTheIndex() -> Bool {
        guard ["moving", "copied"].contains(progress().first) else { return false }
        return !((try? isAbsent(Paths.plainDatabase)) ?? true)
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

    /// Identifies one state of one file. Any write changes it.
    nonisolated private static func stamp(_ info: stat) -> String {
        "\(info.st_ino).\(info.st_size).\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
    }

    /// Move the plain index into the vault. `prepare` holds `vault.lock` and has
    /// mounted the image, if there is one.
    ///
    ///  1. Take the ingest lock, then lock the database against everybody.
    ///  2. Write `moving`. Make and mount the image if there is none.
    ///  3. Copy the file into the vault under a temporary name.
    ///  4. Check the copy: every byte, `integrity_check`, the rows per table.
    ///  5. Write `copied`, give the copy its real name, write `done`.
    ///  6. Delete the plain file, then the record of the move.
    ///
    /// An error before 5 deletes the copy and leaves the plain file in use.
    ///
    /// ⚠️ WHEN THE VAULT HAS AN INDEX ALREADY, that one stays the index. The
    /// plain one can hold records the other does not, so it is not simply
    /// deleted: it moves in beside it, as `lab-index.db.old-<time>`.
    nonisolated static func moveOldIndex(log: (String) -> Void) throws {
        let plain = Paths.plainDatabase
        let incoming = mountPoint.appendingPathComponent("lab-index.db.incoming")
        if mountedNow() { try removeDatabase(incoming) }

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

        // An earlier launch had only the delete left.
        let before = progress()
        if before.count == 3, before[2] == stamp(info), mountedNow() {
            let copy = mountPoint.appendingPathComponent(before[1])
            if try !isAbsent(copy) {
                log("checking the index in the vault…")
                try Database(copy).checkIntegrity()
                return try finish(before[1], stamp(info), log: log)
            }
        }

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

        // 2.
        let beside = try !isAbsent(image) && vaultHasIndex()
        if beside { try remove(moving.path) } else { try record("moving") }
        guard fstat(from, &info) == 0 else { throw Failure("cannot read it") }
        try checkSpace(for: Int64(info.st_size))
        if try isAbsent(image) {
            log("creating the encrypted image…")
            try create()
        }
        if !mountedNow() { try mount() }

        // 🛑 HOLD THE VOLUME OPEN. A quit detaches the image, and the same paths
        // then name an ordinary folder: the "copy in the vault" would be one
        // more plain file. A volume with an open folder does not detach.
        let volume = open(mountPoint.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard volume >= 0 else { throw Failure("the encrypted image did not mount") }
        defer { close(volume) }
        var vault = stat(), support = stat()
        guard fstat(volume, &vault) == 0, stat(Paths.supportDirectory.path, &support) == 0,
              vault.st_dev != support.st_dev else {
            throw Failure("the encrypted image did not mount")
        }

        // 3.
        log("moving \(rows["record"] ?? 0) records into the encrypted vault…")
        let to = openat(volume, incoming.lastPathComponent,
                        O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard to >= 0 else {
            throw Failure("cannot write to the vault: " + String(cString: strerror(errno)))
        }
        defer { close(to) }
        var named = false
        defer { if !named { try? removeDatabase(incoming) } }
        guard fcopyfile(from, to, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
              fcntl(to, F_FULLFSYNC) == 0 else {
            throw Failure("the copy failed: " + String(cString: strerror(errno)))
        }

        // 4.
        log("checking the copy…")
        guard try sameBytes(from, to) else { throw Failure("the copy is not the same") }
        let copy = try Database(incoming)
        defer { copy.close() }
        try copy.checkIntegrity()
        guard try copy.rowsPerTable() == rows else { throw Failure("the copy has other rows") }
        copy.close()

        // Somebody ran `apple-index forget` meanwhile. It must not come back.
        var now = stat()
        guard fstat(from, &info) == 0, lstat(plain.path, &now) == 0,
              now.st_ino == info.st_ino else {
            throw Failure("the old index was deleted during the move")
        }

        // 5.
        log("putting the index in its place…")
        let name = beside ? "lab-index.db.old-\(Int(Date().timeIntervalSince1970))"
                          : databaseInVault.lastPathComponent
        if !beside {
            try record("copied", name, stamp(info))
            // 🛑 A log that is left from another database would be played into
            // this one.
            for suffix in sidecars { try remove(databaseInVault.path + suffix) }
        }
        guard renameatx_np(volume, incoming.lastPathComponent, volume, name,
                           UInt32(RENAME_EXCL)) == 0 else {
            throw Failure("cannot name the copy: " + String(cString: strerror(errno)))
        }
        named = true
        // ⚠️ Down to the disk, through the image, before the original goes.
        _ = fcntl(volume, F_FULLFSYNC)
        sync()
        var arrived = stat(), copied = stat()
        guard lstat(mountPoint.appendingPathComponent(name).path, &arrived) == 0,
              fstat(to, &copied) == 0, arrived.st_dev == vault.st_dev,
              arrived.st_ino == copied.st_ino else {
            throw Failure("the vault went away during the move")
        }
        try finish(name, stamp(info), log: log)
    }

    /// 6. The vault holds the index.
    nonisolated private static func finish(_ name: String, _ stamp: String,
                                           log: (String) -> Void) throws {
        try record("done", name, stamp)
        log("deleting the unencrypted index…")
        try removeDatabase(Paths.plainDatabase)
        // A new vault that an earlier launch could not finish is finished now.
        if name == databaseInVault.lastPathComponent { try remove(unfinished.path) }
        try remove(moving.path)
    }

    /// Whether the vault has an index with something in it. An empty one is
    /// removed: it is what a launch makes, and the old index takes its place.
    nonisolated private static func vaultHasIndex() throws -> Bool {
        guard try !isAbsent(databaseInVault) else { return false }
        do {
            let inside = try Database(databaseInVault)
            defer { inside.close() }
            if try inside.number("SELECT COUNT(*) FROM record") > 0 { return true }
        } catch {
            // Half an index, when its creation did not finish.
            guard try !isAbsent(unfinished) else { throw error }
        }
        try removeDatabase(databaseInVault)
        return false
    }

    /// ⚠️ BEFORE the copy. The image grows on the user's disk, and a disk that
    /// runs full under a mounted image damages more than this copy.
    nonisolated private static func checkSpace(for size: Int64) throws {
        var disk = statfs()
        guard statfs(Paths.supportDirectory.path, &disk) == 0 else {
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

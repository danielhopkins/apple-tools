// Running a helper as a child of the app.
//
// 🛑 THIS IS THE WHOLE REASON THE APP EXISTS. macOS attributes a privacy
// request to the RESPONSIBLE process, which for a child of the app is the app.
// So one Full Disk Access grant on the app covers `apple-mail`, `apple-notes`,
// `apple-messages`, `apple-phone` and `apple-maps` when the APP runs them. A
// launchd agent has no such identity, which is why `apple-index refresh` has
// been a terminal job until now.
//
// 🛑 A tool typed into a terminal is still attributed to the TERMINAL, wherever
// its binary lives. Putting the helpers in the bundle changes nothing about
// that. Only children the app itself spawns inherit the app's grants — except
// the three tools that disclaim, which macOS then keys to this bundle.

import Foundation

struct ChildResult {
    var status: Int32
    var out: String
    var err: String
    var seconds: Double
    /// The deadline stopped it, so `status` is the signal's and says nothing.
    var timedOut = false
    var ok: Bool { status == 0 && !timedOut }
}

enum Child {
    /// The environment every child gets.
    ///
    /// 🛑 THE THREE DISCLAIMING TOOLS RUN AS THE APP, and that is only correct
    /// because the app now holds Calendar, Reminders and Contacts itself.
    ///
    /// `reminders`, `apple-calendar` and `apple-contacts` re-execute themselves
    /// disclaimed, which makes each one its own responsible process. That is
    /// right from a terminal and wrong here: it throws away the app's grants,
    /// and a disclaimed child loses the app's **Full Disk Access** — which
    /// costs `apple contacts` its `has_photo` column and `apple calendar` its
    /// sync tables. `APPLE_TOOLS_OWN_TCC_IDENTITY` makes them skip the re-exec.
    ///
    /// 🛑 THE MARKER STOPS THE DISCLAIM, IT DOES NOT START IT. The name reads
    /// as the opposite of what it does here.
    ///
    /// ⚠️ THIS ONLY WORKS BECAUSE OF TWO ENTITLEMENTS, and without them it
    /// fails silently. `com.apple.security.personal-information.calendars` and
    /// `.addressbook` read as App Sandbox entitlements and are NOT: on macOS
    /// 26+ a non-sandboxed Developer ID app cannot obtain those grants without
    /// them. Measured here — no dialog ever appeared, notarized or not, before
    /// or after a reboot, and every request answered `refused` or `Access
    /// Denied`. Adding the two entitlements granted both immediately. See
    /// `docs/prior-art.md` for where the answer came from.
    static func environment(extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["APPLE_TOOLS_OWN_TCC_IDENTITY"] = "1"
        env["APPLE_TOOLS_TCC_HOST"] = "app"
        // 🛑 A CHILD OF THE APP NEVER ASKS THE APP. Without Full Disk Access on
        // the app, `bin/apple` finds the stores unreadable and calls the proxy,
        // and the proxy runs `bin/apple` again, without end. `ToolProxy` starts
        // the daemon with this environment too, so this one line covers both.
        env["APPLE_TOOLS_PROXY"] = "never"
        // ⚠️ The notes directory goes on PATH too. `apple-notes` and its Python
        // modules live under Resources rather than Helpers, and the `apple`
        // dispatcher finds a tool that is not beside it by looking at PATH.
        var pathParts: [String] = []
        if let helpers = Paths.helpersDirectory { pathParts.append(helpers.path) }
        if let notes = Paths.notesDirectory { pathParts.append(notes.path) }
        if !pathParts.isEmpty {
            env["PATH"] = (pathParts + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
                .joined(separator: ":")
        }
        if let models = Paths.modelsDirectory {
            env["VEC_COREML_DIR"] = models.path
        }
        // ⚠️ A GUI app inherits no terminal, so anything that asks for one gets
        // the answer it deserves. Nothing here may prompt.
        env["APPLE_TOOLS_NONINTERACTIVE"] = "1"
        for (key, value) in extra { env[key] = value }
        return env
    }

    /// Run a child to completion and collect everything it said.
    ///
    /// ⚠️ Reads both pipes on their own threads. Draining stdout first and stderr
    /// afterwards deadlocks as soon as a child writes more than a pipe buffer to
    /// stderr, and `apple mail` does exactly that when it reports a scan depth.
    /// - Parameter started: called with the live `Process` once it is running,
    ///   on the caller's thread.
    ///
    ///   🛑 THIS IS WHAT MAKES CANCEL POSSIBLE. `Indexer.cancel()` terminates
    ///   `current`, and `current` was never assigned, because `run` built its
    ///   own `Process` locally and never handed it back. So `cancel()`
    ///   terminated nothing, and the only thing that stopped a running embed
    ///   was the six-hour deadline. Nothing called it either, which is why the
    ///   dead code was invisible.
    @discardableResult
    static func run(_ executable: URL, _ arguments: [String],
                    extraEnvironment: [String: String] = [:],
                    timeout: TimeInterval = 900,
                    input: Data? = nil,
                    onStart: ((Process) -> Void)? = nil) -> ChildResult {
        let started = Date()
        let task = Process()
        task.executableURL = executable
        task.arguments = arguments
        task.environment = environment(extra: extraEnvironment)
        let outPipe = Pipe(), errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe
        let inPipe = input.map { _ in Pipe() }
        task.standardInput = inPipe ?? FileHandle.nullDevice

        var outData = Data(), errData = Data()
        let lock = NSLock()
        let group = DispatchGroup()
        for (pipe, sink) in [(outPipe, { outData.append($0) }),
                             (errPipe, { errData.append($0) })]
                as [(Pipe, (Data) -> Void)] {
            group.enter()
            DispatchQueue.global().async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                lock.lock(); sink(data); lock.unlock()
                group.leave()
            }
        }

        // Its exit counts like the end of its output: `group` is empty when all
        // three have happened.
        group.enter()
        task.terminationHandler = { _ in group.leave() }
        do { try task.run() } catch {
            group.leave()
            return ChildResult(status: 127, out: "",
                               err: "cannot run \(executable.path): \(error)",
                               seconds: 0)
        }

        onStart?(task)

        if let input, let handle = inPipe?.fileHandleForWriting {
            // ⚠️ A child that is gone already must not take the app with it.
            _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? handle.write(contentsOf: input)
            try? handle.close()
        }

        // A deadline, because a wedged Mail can hang an Apple Event for minutes
        // and the scheduler must not be held by one.
        //
        // 🛑 SIGTERM IS A REQUEST, so SIGKILL follows. And after that this
        // returns whatever happens: a grandchild that left the group can hold
        // the pipes open for ever.
        var timedOut = false
        if group.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            stop(task, SIGTERM)
            if group.wait(timeout: .now() + 5) == .timedOut {
                stop(task, SIGKILL)
                _ = group.wait(timeout: .now() + 5)
            }
        }

        lock.lock(); defer { lock.unlock() }
        return ChildResult(
            // ⚠️ `terminationStatus` raises while the child runs.
            status: task.isRunning ? -1 : task.terminationStatus,
            out: String(data: outData, encoding: .utf8) ?? "",
            err: String(data: errData, encoding: .utf8) ?? "",
            seconds: Date().timeIntervalSince(started),
            timedOut: timedOut)
    }

    /// Signal a child and everything it started. `Process` gives each child its
    /// own process group (measured on macOS 27), so this does not reach the app.
    ///
    /// 🛑 A process that never started has pid 0, and `kill(0)` signals the
    /// group of the app itself.
    static func stop(_ task: Process, _ signal: Int32) {
        guard task.processIdentifier > 0 else { return }
        if kill(-task.processIdentifier, signal) != 0, task.isRunning {
            kill(task.processIdentifier, signal)
        }
    }

    /// Stop a child that nobody waits for: ask, and after `grace` do not ask.
    static func end(_ task: Process, grace: TimeInterval = 2) {
        stop(task, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            // ⚠️ Its pid is its own for as long as it runs.
            if task.isRunning { stop(task, SIGKILL) }
        }
    }

    /// Run one of the eight tools through the `apple` dispatcher.
    static func apple(_ arguments: [String], timeout: TimeInterval = 120) -> ChildResult {
        guard let helpers = Paths.helpersDirectory else {
            return ChildResult(status: 127, out: "",
                               err: "no `apple` dispatcher found on this machine",
                               seconds: 0)
        }
        return run(helpers.appendingPathComponent("apple"), arguments, timeout: timeout)
    }
}

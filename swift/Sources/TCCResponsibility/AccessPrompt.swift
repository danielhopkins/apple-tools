import Darwin
import Foundation

/// Whether to open a permission window, and what to say when we do not.
///
/// 🛑 A PERMISSION REQUEST DOES NOT RETURN UNTIL A PERSON ANSWERS IT. An agent
/// or a scheduled job that reads Calendar with no grant used to wait on a window
/// nobody could see; one waited for over an hour. So a tool asks only when a
/// person seems to be there, waits a limited time, and otherwise exits 77.
///
/// ⚠️ This covers Reminders, Calendars and Contacts, not Automation: a contact
/// note write (`NoteWriter`) can still open a window and wait on it.
public enum AccessPrompt {
    /// `EX_NOPERM` from sysexits. `reminders`, `apple-calendar` and
    /// `apple-contacts` exit with it when they lack that permission.
    public static let noPermission: Int32 = 77

    /// How long a window may stay unanswered.
    public static let timeout: TimeInterval = 60

    public enum Answer: Equatable { case granted, refused(String?), timedOut }

    /// Why this process must not open a window, or nil when it may.
    ///
    /// ⚠️ A terminal on stdin is a guess, not proof: agents run in terminals too.
    /// `APPLE_TOOLS_NONINTERACTIVE` is how one says so, and it wins over
    /// everything, `request-access` included. `timeout` covers the rest.
    static func reasonNotToAsk(explicit: Bool, stdinIsTerminal: Bool,
                               environment: [String: String]) -> String? {
        if !["", "0"].contains(environment["APPLE_TOOLS_NONINTERACTIVE"] ?? "") {
            return "APPLE_TOOLS_NONINTERACTIVE is set"
        }
        return explicit || stdinIsTerminal ? nil : "stdin is not a terminal"
    }

    /// Run `request` and wait for its answer, but not forever.
    static func ask(timeout: TimeInterval = timeout,
                    _ request: (@escaping (Bool, Error?) -> Void) -> Void) -> Answer {
        let done = DispatchSemaphore(value: 0)
        var answer = Answer.timedOut
        request { granted, error in
            answer = granted ? .granted : .refused(error?.localizedDescription)
            done.signal()
        }
        // Read `answer` only after the signal; a late one may still be writing.
        return done.wait(timeout: .now() + timeout) == .success ? answer : .timedOut
    }

    /// Ask for a permission that is still `notDetermined`. Returns only when it
    /// was granted.
    /// - Parameter explicit: the user ran `request-access`, so ask even with no
    ///   terminal on stdin.
    public static func require(_ service: String, explicit: Bool,
                               _ request: (@escaping (Bool, Error?) -> Void) -> Void) {
        if let reason = reasonNotToAsk(
            explicit: explicit, stdinIsTerminal: isatty(STDIN_FILENO) == 1,
            environment: ProcessInfo.processInfo.environment) {
            stop("no \(service) permission yet, and this command did not ask for it "
                + "because \(reason).\n\(howToAsk)")
        }
        switch ask(request) {
        case .granted:
            return
        case .refused(let detail):
            stop("\(service) access was not granted\(detail.map { ": \($0)" } ?? "")\n"
                + "Grant it in \(settings(service)).")
        case .timedOut:
            stop("nobody answered the \(service) permission window in "
                + "\(Int(timeout)) seconds.\n\(howToAsk)")
        }
    }

    /// Report a missing permission and exit.
    public static func stop(_ message: String) -> Never {
        FileHandle.standardError.write(Data("error: \(message)\n".utf8))
        exit(noPermission)
    }

    /// ⚠️ THIS executable, not `apple <tool>`: the dispatcher may run the copy
    /// inside the app, which holds a different grant.
    public static var howToAsk: String {
        "A person at this Mac can ask for it: \(CommandLine.arguments[0]) request-access"
    }

    public static func settings(_ service: String) -> String {
        "System Settings → Privacy & Security → \(service) → \(grantee)"
    }

    /// The name System Settings shows. macOS gives a tool inside AppleTools.app
    /// the app's own grant, even when it runs disclaimed.
    static var grantee: String {
        let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path
            ?? CommandLine.arguments[0]
        return grantee(path: path)
    }

    static func grantee(path: String) -> String {
        path.contains("/AppleTools.app/Contents/")
            ? "AppleTools" : (path as NSString).lastPathComponent
    }
}

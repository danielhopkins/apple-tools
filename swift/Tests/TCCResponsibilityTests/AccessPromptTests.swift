import XCTest
@testable import TCCResponsibility

/// No test here asks macOS for anything: the request is a closure.
final class AccessPromptTests: XCTestCase {
    private func reason(explicit: Bool = false, terminal: Bool,
                        _ environment: [String: String] = [:]) -> String? {
        AccessPrompt.reasonNotToAsk(
            explicit: explicit, stdinIsTerminal: terminal, environment: environment)
    }

    func testAsksOnlyWhenAPersonSeemsToBeThere() {
        XCTAssertNil(reason(terminal: true))
        XCTAssertNotNil(reason(terminal: false))
    }

    func testRequestAccessNeedsNoTerminal() {
        XCTAssertNil(reason(explicit: true, terminal: false))
    }

    func testNonInteractiveWinsOverEverything() {
        let on = ["APPLE_TOOLS_NONINTERACTIVE": "1"]
        XCTAssertNotNil(reason(terminal: true, on))
        XCTAssertNotNil(reason(explicit: true, terminal: true, on))
        for off in ["", "0"] {
            XCTAssertNil(reason(terminal: true, ["APPLE_TOOLS_NONINTERACTIVE": off]))
        }
    }

    func testAnUnansweredRequestEnds() {
        let started = Date()
        XCTAssertEqual(AccessPrompt.ask(timeout: 0.2) { _ in }, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testAnswersArePassedOn() {
        XCTAssertEqual(AccessPrompt.ask { $0(true, nil) }, .granted)
        XCTAssertEqual(AccessPrompt.ask { $0(false, nil) }, .refused(nil))
        XCTAssertEqual(
            AccessPrompt.ask { answer in
                DispatchQueue.global().async { answer(true, nil) }
            }, .granted)
    }

    func testTheNameInSystemSettings() {
        XCTAssertEqual(
            AccessPrompt.grantee(path: "/Applications/AppleTools.app/Contents/Helpers/reminders"),
            "AppleTools")
        XCTAssertEqual(
            AccessPrompt.grantee(path: "/opt/homebrew/Cellar/apple-tools/1/bin/apple-calendar"),
            "apple-calendar")
    }
}

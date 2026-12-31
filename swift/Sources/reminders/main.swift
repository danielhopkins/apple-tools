import AppleToolsStyle
import Foundation
import RemindersLibrary

/// Arguments that only print something and never touch the store. Asking for
/// TCC access for these is wrong: it makes `--help` prompt on a fresh machine,
/// and makes completion-script generation fail wherever access isn't granted
/// (a build box, or `make completions` before the user has approved anything).
private let infoOnlyArguments: Set<String> = [
    "-h", "--help", "help",
    "--version",
    "--generate-completion-script",
    // `status` reports the permission state and must never ask for it —
    // requesting access here would make the one command you run to diagnose a
    // missing grant be the thing that prompts for it.
    "status",
]

private let wantsInfoOnly = CommandLine.arguments.dropFirst().contains {
    infoOnlyArguments.contains($0)
}

if let help = HelpColor.requested(root: CLI.self, arguments: CommandLine.arguments) {
    print(help)
    exit(0)
} else {
    // `request-access` asks for itself, on its own terms. Compare the position,
    // not the words: a reminder's text may contain it.
    if !wantsInfoOnly && CommandLine.arguments.dropFirst().first != "request-access" {
        Reminders.requireAccess()
    }
    CLI.main()
}

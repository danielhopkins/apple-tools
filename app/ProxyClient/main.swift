// The signed client that hands an `apple` command to the app.
//
// 🛑 IT EXISTS TO BE SIGNED. A Python or shell client works just as well over
// the socket, and the app cannot tell one from any other script on the machine:
// their code identity is `/usr/bin/python3`, signed by Apple. A Mach-O signed
// with this developer's identity gives the app something to check.
//
// ⚠️ It is still not a boundary. Anything running as this user can execute this
// binary and read its output. See `PeerIdentity.swift`.
//
// Exit 250 means "the app did not run the command", which `bin/apple` reads as
// "run the tool directly". 🛑 So never exit 250 once the request is sent and the
// reply is lost: the tool may have run, and a second `reminders add` makes a
// second reminder. That case exits 74 (EX_IOERR) with a message. Every other
// code is the real tool's own, and passes through unchanged, because callers
// branch on 1 vs 2 vs 64 vs 75.

import Foundation

// 🛑 `--serve` makes this the DAEMON. The app spawns it that way, because a
// socket bound by the app process itself refuses every outside connection. See
// Serve.swift for the measurement.
if CommandLine.arguments.count >= 5, CommandLine.arguments[1] == "--serve" {
    Serve.run(socketPath: CommandLine.arguments[2],
              dispatcher: CommandLine.arguments[3],
              logPath: CommandLine.arguments[4])
}

let socketPath = NSString(string:
    "~/Library/Application Support/apple-tools/tools.sock").expandingTildeInPath

func giveUp(_ reason: String? = nil) -> Never {
    if let reason {
        FileHandle.standardError.write(Data(
            "error: AppleTools did not run the command: \(reason)\n".utf8))
    }
    exit(250)
}

// 🛑 BEFORE `socket()`. With stdin closed (`<&-`), descriptor 0 is free and the
// socket would take it, and the tool would get the socket as its stdin.
if fcntl(STDIN_FILENO, F_GETFD) < 0 { _ = open("/dev/null", O_RDONLY) }

guard FileManager.default.fileExists(atPath: socketPath) else { giveUp() }

let handle = socket(AF_UNIX, SOCK_STREAM, 0)
guard handle >= 0 else { giveUp() }

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8)
guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { giveUp() }
withUnsafeMutablePointer(to: &address.sun_path) { raw in
    raw.withMemoryRebound(to: CChar.self, capacity: pathBytes.count + 1) { out in
        for (index, byte) in pathBytes.enumerated() { out[index] = CChar(byte) }
        out[pathBytes.count] = 0
    }
}
let size = socklen_t(MemoryLayout<sockaddr_un>.size)
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(handle, $0, size) }
}
guard connected == 0 else { giveUp() }
SocketIO.noSigpipe(handle)

// ⚠️ A generous deadline. `apple mail search --field content` reads 40,000
// message bodies and takes ten seconds on a cold store.
var deadline = timeval(tv_sec: 1800, tv_usec: 0)
setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, &deadline,
           socklen_t(MemoryLayout<timeval>.size))

// 🛑 A TERMINAL BECOMES /dev/null. The tool's output arrives only when the tool
// ends, so a tool that finds a terminal and asks "Delete it? [y/N]" would wait
// for an answer to a question nobody can see.
let input = isatty(STDIN_FILENO) == 1 ? open("/dev/null", O_RDONLY) : STDIN_FILENO

guard let folder = getcwd(nil, 0) else {
    giveUp("the current folder is not available: \(String(cString: strerror(errno)))")
}

// 🛑 "run-here", NOT "run" WITH MORE KEYS. An app from before this one ignores
// what it does not know, so it would run the command with empty input in its own
// folder. It refuses an op it does not know, and then nothing has run.
let request: [String: Any] = ["op": "run-here",
                              "args": Array(CommandLine.arguments.dropFirst()),
                              "cwd": String(cString: folder)]
guard var payload = try? JSONSerialization.data(withJSONObject: request) else { giveUp() }
payload.append(0x0A)
// The app runs nothing until the newline arrives, so a short write is a 250.
guard SocketIO.send(handle, payload, descriptor: input) else { giveUp() }

var data = Data()
var buffer = [UInt8](repeating: 0, count: 65536)
while true {
    let got = read(handle, &buffer, buffer.count)
    if got <= 0 { break }
    data.append(contentsOf: buffer[0..<got])
    if data.last == 0x0A { break }
}
close(handle)

guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
    FileHandle.standardError.write(Data("""
        error: AppleTools did not send the result. The command may have \
        run; check before you run it again.

        """.utf8))
    exit(74)
}
// `ok: false` is a refusal, or a tool that did not start. Nothing ran.
guard reply["ok"] as? Bool == true else {
    let reason = reply["error"] as? String ?? "it gave no reason"
    giveUp(reason.hasPrefix("expected {op:\"run\"")
           ? "the open app is an older version. Quit AppleTools and open it again."
           : reason)
}

FileHandle.standardOutput.write((reply["stdout"] as? String ?? "").data(using: .utf8)!)
FileHandle.standardError.write((reply["stderr"] as? String ?? "").data(using: .utf8)!)
exit(Int32(reply["status"] as? Int ?? 0))

// Whole writes, and one file descriptor, over the proxy socket.
//
// 🛑 THE CALLER'S STDIN TRAVELS AS A DESCRIPTOR, NEVER AS BYTES. A client that
// copied stdin would have to read it first, and that breaks three callers:
//
//   - an agent or ssh whose stdin is an open pipe nobody closes: the copy never
//     ends, for a command that never reads stdin
//   - `while read id; do apple …; done < ids`: the copy eats the rest of `ids`
//   - a refused request: `bin/apple` runs the tool directly, and by then the
//     input is gone
//
// A descriptor has none of these, and no size or encoding limit either.

import Foundation

enum SocketIO {
    /// 🛑 Per socket, not `signal(SIGPIPE, SIG_IGN)`. A write to a caller that
    /// left must return EPIPE; the default signal ends the whole daemon, and
    /// every other command in flight loses its reply.
    static func noSigpipe(_ socket: Int32) {
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on,
                   socklen_t(MemoryLayout<Int32>.size))
    }

    /// Send all of `data`, with `descriptor` attached to its first byte.
    static func send(_ socket: Int32, _ data: Data, descriptor: Int32? = nil) -> Bool {
        data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                var part = iovec(
                    iov_base: UnsafeMutableRawPointer(mutating: raw.baseAddress! + done),
                    iov_len: raw.count - done)
                var control = rights(done == 0 ? descriptor : nil)
                let sent = control.withUnsafeMutableBytes { room in
                    withUnsafeMutablePointer(to: &part) { part in
                        var message = msghdr()
                        message.msg_iov = part
                        message.msg_iovlen = 1
                        if !room.isEmpty {
                            message.msg_control = room.baseAddress
                            message.msg_controllen = socklen_t(room.count)
                        }
                        return sendmsg(socket, &message, 0)
                    }
                }
                if sent < 0 && errno == EINTR { continue }
                if sent <= 0 { return false }
                done += sent
            }
            return true
        }
    }

    /// Read one newline-terminated message and the descriptor sent with it.
    /// The caller closes the descriptor. `nil` data means the message was cut
    /// short, so the sender is gone and nothing may run.
    static func receiveLine(_ socket: Int32) -> (data: Data?, descriptor: Int32?) {
        var data = Data()
        var descriptor: Int32?
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.last != 0x0A {
            var control = rights(-1)
            var received: socklen_t = 0
            let got = buffer.withUnsafeMutableBytes { bytes in
                control.withUnsafeMutableBytes { room in
                    var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                    return withUnsafeMutablePointer(to: &part) { part in
                        var message = msghdr()
                        message.msg_iov = part
                        message.msg_iovlen = 1
                        message.msg_control = room.baseAddress
                        message.msg_controllen = socklen_t(room.count)
                        let got = recvmsg(socket, &message, 0)
                        received = message.msg_controllen
                        return got
                    }
                }
            }
            if got < 0 && errno == EINTR { continue }
            if got <= 0 { return (nil, descriptor) }
            if received >= 16, control[1] == SOL_SOCKET, control[2] == SCM_RIGHTS {
                if let earlier = descriptor { close(earlier) }
                descriptor = control[3]
                _ = fcntl(control[3], F_SETFD, FD_CLOEXEC)
            }
            data.append(contentsOf: buffer[0..<got])
        }
        return (data, descriptor)
    }

    /// `struct cmsghdr` and one `int`, which is what CMSG_LEN(sizeof(int)) lays
    /// out on macOS. Swift cannot import the CMSG macros.
    private static func rights(_ descriptor: Int32?) -> [Int32] {
        guard let descriptor else { return [] }
        return [16, SOL_SOCKET, SCM_RIGHTS, descriptor]
    }
}

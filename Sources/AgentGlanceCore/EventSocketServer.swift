import Darwin
import Foundation
import os

/// Listens on a Unix socket for envelopes from `agent-glance-hook`: one JSON message per
/// connection, read to EOF. Idle cost is zero: it only wakes when a hook connects.
public final class EventSocketServer: @unchecked Sendable {
    private let path: URL
    private let onEvent: @Sendable (HookEvent) -> Void
    private let queue = DispatchQueue(label: "agentglance.socket")
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    /// The hook keeps payloads up to 8 MB; the envelope adds a few bytes.
    static let maxMessage = (8 << 20) + 4096
    /// How long one connection may take in all: a client that stalls can't hold up the rest.
    static let clientDeadline: TimeInterval = 1

    public init(path: URL, onEvent: @escaping @Sendable (HookEvent) -> Void) throws {
        self.path = path
        self.onEvent = onEvent
        unlink(path.path)  // a stale socket file from a previous run would block bind()
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, SOMAXCONN) == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(.init(rawValue: err) ?? .EIO)
        }
        chmod(path.path, 0o600)  // only this user's processes may connect
        listenFD = fd
    }

    public func start() {
        guard source == nil, listenFD >= 0 else { return }
        // The handlers only ever see this fd, never `self.listenFD`, and the fd is closed only
        // once the source is fully cancelled, so a restart can't hand them a reused number.
        let fd = listenFD
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let onEvent = onEvent
        src.setEventHandler { Self.acceptOne(fd, onEvent: onEvent) }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }

    public func stop() {
        if let source {
            source.cancel()  // closes the fd
        } else if listenFD >= 0 {
            close(listenFD)
        }
        source = nil
        listenFD = -1
        unlink(path.path)
    }

    /// One hook message per connection, read to EOF. Connections are taken one at a time, in
    /// order, so a session's events are applied in the order its hooks ran.
    private static func acceptOne(_ listenFD: Int32, onEvent: @Sendable (HookEvent) -> Void) {
        let client = accept(listenFD, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var nosigpipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        let deadline = Date().addingTimeInterval(clientDeadline)
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < maxMessage, Date() < deadline {
            let n = read(client, &buf, buf.count)
            if n > 0 { data.append(buf, count: n); continue }
            if n < 0, errno == EAGAIN || errno == EINTR { continue }  // a slow writer: until the deadline
            break  // EOF or an error
        }
        guard !data.isEmpty else { return }
        do {
            onEvent(try JSONDecoder().decode(HookEvent.self, from: data))
        } catch {
            // Never the payload itself: it can hold prompts, commands and paths.
            let name = Self.eventName(in: data) ?? "unknown"
            log.error("Dropped a hook message that didn't decode: event \(name, privacy: .public), \(data.count) bytes")
        }
    }

    private static let log = Logger(subsystem: "com.agentglance.app", category: "socket")

    /// Just the hook event's name, for the log line when the rest doesn't decode.
    static func eventName(in data: Data) -> String? {
        struct Envelope: Decodable {
            struct Payload: Decodable { let hook_event_name: String? }
            let payload: Payload?
        }
        guard let name = (try? JSONDecoder().decode(Envelope.self, from: data))?.payload?.hook_event_name,
              name.count <= 64, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return name
    }
}

//
//  FlekJITPort.swift
//  LiveContainerSwiftUI
//
//  Where FlekJIT finds this iPhone's pairing service, the one StikJIT starts
//  JIT through.
//
//  The service has no fixed port. iOS gives a listener the next free port
//  when it starts, counting up from 49152 after a boot, so the service is on
//  49152 as a rule, and that is what StikJIT assumes. But the daemon behind it
//  (remotepairingdeviced) restarts while the phone is up, several times a day
//  in the phone's own memory reports, and one that finds 49152 taken at that
//  moment gets another port, which it keeps until it restarts again or the
//  phone does. Until then every JIT start timed out with the VPN connected,
//  and a restart of the phone was what put it right. Other apps built on
//  StikJIT found the same (Playport #55, Henge #67).
//
//  So the port is found rather than assumed: the one that answered last, then
//  49152, then every port the phone listens on, each asked whether it is the
//  service. Through the VPN 10.7.0.1 is this phone, so a port that answers
//  there is this phone's own, whatever other phones are on the network.
//
//  What was found is kept in the shared defaults, for the launch to hand to
//  the helper (LCBootstrap, StikJITHeadless), and for the check (LCUtils) and
//  the report's log (LCDeviceLog).
//

import Darwin
import Foundation

enum FlekJITPort {
    /// Where the service is after a boot, and StikJIT's default.
    static let usual: UInt16 = 49152
    /// The address that stands for this device through the VPN.
    static let deviceAddress = "10.7.0.1"
    /// The port last found. Read by LCBootstrap, LCUtils and LCDeviceLog too.
    static let defaultsKey = "LCBuiltInJITPort"

    enum Source {
        /// The port that answered the last time.
        case known
        /// 49152.
        case usual
        /// Found by asking every port the phone listens on.
        case search

        var reportName: String {
            switch self {
            case .known: return "the one found before"
            case .usual: return "the usual one"
            case .search: return "found by searching"
            }
        }
    }

    struct Found {
        let port: UInt16
        let source: Source
    }

    /// What looking for the service found.
    struct Lookup {
        /// Where it answers, if it does.
        let found: Found?
        /// Where it does not: the port that takes every connection through
        /// the VPN and drops it as it comes, before anything is said. This
        /// iPhone's service does that while it has no host paired, FlekDeck
        /// included: "Rejecting TCP control channel connection from
        /// launchd-managed socket", after "no hosts being paired", in the
        /// iPhone's own log (iOS 27.2.1). A new pairing file is what puts that
        /// right: no port answers until then, so none is searched.
        let turnedDownOn: UInt16?
    }

    /// What a port did with the handshake.
    enum Reply {
        /// The pairing service answered it.
        case answered
        /// The connection was taken, and dropped before any answer.
        case turnedDown
        /// No connection, no answer in time, or another service's.
        case none
    }

    /// One search at a time: a second would only repeat the first.
    private static let queue = DispatchQueue(label: "com.fs.flekdeck.jitPort", qos: .userInitiated)

    /// When a search last asked every port and found nothing, by the system's
    /// uptime. Used on `queue` only.
    private static var foundNothingAt: TimeInterval?

    private static var defaults: UserDefaults { LCUtils.appGroupUserDefault }

    /// The port last found, or 49152.
    static var known: UInt16 {
        let stored = defaults.integer(forKey: defaultsKey)
        return (1024...65535).contains(stored) ? UInt16(stored) : usual
    }

    /// Finds the port the service answers on, and keeps it.
    /// - Parameters:
    ///   - search: Whether every port may be asked, as `search` does, where
    ///     the port that answered last and 49152 do not answer.
    ///   - willSearch: Called on the main queue as the search begins.
    /// - Returns: No port found where nothing answers: the VPN is not up, the
    ///   phone is on mobile data, or, with `search` off, the service has
    ///   moved. Where the service turns connections down, its port, and no
    ///   search.
    static func find(search: Bool, willSearch: (() -> Void)? = nil) async -> Lookup {
        await withCheckedContinuation { continuation in
            queue.async {
                let quick = findQuickly()
                if quick.found != nil || quick.turnedDownOn != nil || !search {
                    continuation.resume(returning: quick)
                } else {
                    continuation.resume(returning: Lookup(found: searchNow(willSearch: willSearch), turnedDownOn: nil))
                }
            }
        }
    }

    /// Asks every port the phone listens on, for where the port that
    /// answered last and 49152 have just not answered, and keeps what it
    /// finds. Where there is nothing to find it takes the longest: 12.6
    /// seconds on an iPhone with iOS 27.2.1.
    /// - Parameters:
    ///   - interval: Less than this many seconds after a search that found
    ///     nothing, that answer stands and no other is made: for a caller
    ///     that asks over and over.
    ///   - willSearch: Called on the main queue as the search begins.
    static func search(atMostEvery interval: TimeInterval = 0, willSearch: (() -> Void)? = nil) async -> Found? {
        await withCheckedContinuation { continuation in
            queue.async {
                if let foundNothingAt, ProcessInfo.processInfo.systemUptime - foundNothingAt < interval {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: searchNow(willSearch: willSearch))
                }
            }
        }
    }

    /// The port that answered last, and 49152.
    private static func findQuickly() -> Lookup {
        // For trying the search out on a phone whose service has not moved:
        // passed as a launch argument from Xcode, -FlekJITForcePortSearch YES.
        if UserDefaults.standard.bool(forKey: "FlekJITForcePortSearch") {
            return Lookup(found: nil, turnedDownOn: nil)
        }
        let last = known
        var droppedHandshake: [UInt16] = []
        switch reply(at: last) {
        case .answered:
            return Lookup(found: Found(port: last, source: last == usual ? .usual : .known), turnedDownOn: nil)
        case .turnedDown:
            droppedHandshake.append(last)
        case .none:
            break
        }
        // Even after a port that dropped the handshake: that may have been
        // another listener, with the service back on 49152 since.
        if last != usual {
            switch reply(at: usual) {
            case .answered:
                remember(usual)
                return Lookup(found: Found(port: usual, source: .usual), turnedDownOn: nil)
            case .turnedDown:
                droppedHandshake.append(usual)
            case .none:
                break
            }
        }
        // Only through the VPN is 10.7.0.1 this iPhone: without one the
        // address leads out to the network.
        guard !droppedHandshake.isEmpty, isRoutedThroughTunnel(),
              let port = droppedHandshake.first(where: { dropsUnspokenConnection(at: $0) }) else {
            return Lookup(found: nil, turnedDownOn: nil)
        }
        return Lookup(found: nil, turnedDownOn: port)
    }

    private static func searchNow(willSearch: (() -> Void)?) -> Found? {
        // Without a tunnel to the device the address leads to the Wi-Fi's
        // router, which is no place to ask sixteen thousand ports.
        guard isRoutedThroughTunnel() else {
            return nil
        }
        if let willSearch {
            DispatchQueue.main.async(execute: willSearch)
        }
        guard let port = searchPorts() else {
            foundNothingAt = ProcessInfo.processInfo.systemUptime
            return nil
        }
        foundNothingAt = nil
        remember(port)
        return Found(port: port, source: .search)
    }

    private static func remember(_ port: UInt16) {
        defaults.set(Int(port), forKey: defaultsKey)
    }

    // MARK: Asking a port

    /// What a host sends first: a handshake, as idevice frames it
    /// (remote_pairing/socket.rs) — "RPPairing", the length as two bytes, and
    /// the message as JSON. It asks for nothing to be paired; the service only
    /// answers with a handshake of its own, which starts with the same word.
    /// These bytes were tried on an iPhone with iOS 27: port 49152 answered
    /// them at once, lockdown's port not at all.
    private static let handshake: Data = {
        let json = Data(#"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}"#.utf8)
        var frame = Data(magic)
        frame.append(UInt8(json.count >> 8))
        frame.append(UInt8(json.count & 0xff))
        frame.append(json)
        return frame
    }()

    private static let magic = Array("RPPairing".utf8)

    /// Whether the service is on `port`: it takes the connection and answers
    /// the handshake in kind.
    static func answers(at port: UInt16, connectTimeout: TimeInterval = 0.7, replyTimeout: TimeInterval = 1.5) -> Bool {
        reply(at: port, connectTimeout: connectTimeout, replyTimeout: replyTimeout) == .answered
    }

    /// What `port` does with the handshake. The service answers it in kind;
    /// another service on the port does not, and the time either can take is
    /// bounded, so nothing is waited on for long. A port that drops the
    /// connection unanswered may be the service turning it down
    /// (`Lookup.turnedDownOn`), which resets it, as the handshake is left
    /// unread.
    static func reply(at port: UInt16, connectTimeout: TimeInterval = 0.7, replyTimeout: TimeInterval = 1.5) -> Reply {
        guard let fd = connectedSocket(port: port, timeout: connectTimeout) else {
            return .none
        }
        defer { close(fd) }
        if let error = sendAll(handshake, on: fd, timeout: replyTimeout) {
            return isDropped(error) ? .turnedDown : .none
        }
        var received = [UInt8]()
        let deadline = Date().addingTimeInterval(replyTimeout)
        var buffer = [UInt8](repeating: 0, count: 64)
        while received.count < magic.count {
            let remaining = deadline.timeIntervalSinceNow
            // An end or an error is something to read too: recv says which.
            guard remaining > 0, wait(fd, for: Int16(POLLIN | POLLHUP | POLLERR), timeout: remaining) else {
                return .none
            }
            let count = recv(fd, &buffer, buffer.count, 0)
            let error = count < 0 ? errno : 0
            if error == EAGAIN || error == EINTR {
                continue
            }
            if count <= 0 {
                // Closed or reset by the other end, before it had answered.
                return received.isEmpty && (count == 0 || isDropped(error)) ? .turnedDown : .none
            }
            received.append(contentsOf: buffer[0..<count])
        }
        return Array(received.prefix(magic.count)) == magic ? .answered : .none
    }

    /// Whether `port` drops a connection that says nothing, within `timeout`.
    /// The service decides as a connection comes in, while no host is
    /// paired; another listener that dropped the handshake, for not knowing
    /// it, would wait to be spoken to, or speak first.
    private static func dropsUnspokenConnection(at port: UInt16, connectTimeout: TimeInterval = 0.7, within timeout: TimeInterval = 1) -> Bool {
        guard let fd = connectedSocket(port: port, timeout: connectTimeout) else {
            return false
        }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 64)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, wait(fd, for: Int16(POLLIN | POLLHUP | POLLERR), timeout: remaining) else {
                return false
            }
            let count = recv(fd, &buffer, buffer.count, 0)
            let error = count < 0 ? errno : 0
            if error == EAGAIN || error == EINTR {
                continue
            }
            return count == 0 || isDropped(error)
        }
    }

    /// The errors of a connection the other end has dropped.
    private static func isDropped(_ error: Int32) -> Bool {
        error == ECONNRESET || error == EPIPE || error == ENOTCONN
    }

    private static func connectedSocket(port: UInt16, timeout: TimeInterval) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return nil
        }
        prepare(fd)
        var address = deviceSocketAddress(port: port)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 || (errno == EINPROGRESS && wait(fd, for: Int16(POLLOUT), timeout: timeout) && socketError(fd) == 0) {
            return fd
        }
        close(fd)
        return nil
    }

    /// Nil once all of `data` is sent; otherwise the socket's error, or
    /// ETIMEDOUT.
    private static func sendAll(_ data: Data, on fd: Int32, timeout: TimeInterval) -> Int32? {
        let bytes = [UInt8](data)
        var sent = 0
        let deadline = Date().addingTimeInterval(timeout)
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            if count > 0 {
                sent += count
                continue
            }
            let error = count < 0 ? errno : EIO
            guard error == EAGAIN || error == EINTR else {
                return error
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, wait(fd, for: Int16(POLLOUT), timeout: remaining) else {
                return ETIMEDOUT
            }
        }
        return nil
    }

    // MARK: Searching

    /// Every port the phone listens on, in order, each asked in turn, until
    /// one is the service. Connections go out a batch at a time and those that
    /// are taken within the batch's moment are the open ports; most are not
    /// answered at all, so the moment is what a batch costs. The two ports
    /// just tried are asked again with the rest: one may only have been slow.
    private static func searchPorts() -> UInt16? {
        let batch = batchSize()
        var start = Int(usual)
        while start <= 65535 {
            let end = min(start + batch - 1, 65535)
            for port in openPorts(in: start...end) where port != lockdownPort {
                if answers(at: port) {
                    return port
                }
            }
            start = end + 1
        }
        return nil
    }

    /// Open on every phone, and never the pairing service.
    private static let lockdownPort: UInt16 = 62078

    private static func openPorts(in ports: ClosedRange<Int>, wait: TimeInterval = 0.3) -> [UInt16] {
        var polled: [pollfd] = []
        var portOf: [Int32: UInt16] = [:]
        defer {
            for fd in portOf.keys {
                close(fd)
            }
        }
        for port in ports {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                // Out of descriptors: what was opened so far is the batch.
                break
            }
            prepare(fd)
            portOf[fd] = UInt16(port)
            var address = deviceSocketAddress(port: UInt16(port))
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 || errno == EINPROGRESS {
                polled.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0))
            }
        }
        var open: [UInt16] = []
        var waiting = polled.count
        let deadline = Date().addingTimeInterval(wait)
        // Until every connection has been taken or turned down, or the moment
        // is over: through the VPN a closed port may say nothing at all.
        while waiting > 0 {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            let ready = poll(&polled, nfds_t(polled.count), Int32(max(1, remaining * 1000)))
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { break }
            for index in polled.indices where polled[index].fd >= 0 && polled[index].revents != 0 {
                let fd = polled[index].fd
                if socketError(fd) == 0, let port = portOf[fd] {
                    open.append(port)
                }
                // Left out of the next poll; closed with the rest.
                polled[index].fd = -1
                polled[index].revents = 0
                waiting -= 1
            }
        }
        return open.sorted()
    }

    /// As many connections at once as descriptors allow, raised first as far
    /// as the system lets an app, with room left for the rest of the app.
    private static func batchSize() -> Int {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            return 128
        }
        let wanted = min(limit.rlim_max, 4096)
        if limit.rlim_cur < wanted {
            var raised = limit
            raised.rlim_cur = wanted
            if setrlimit(RLIMIT_NOFILE, &raised) == 0 {
                limit = raised
            }
        }
        return max(32, min(512, Int(limit.rlim_cur) - 256))
    }

    // MARK: Sockets

    private static func deviceSocketAddress(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, deviceAddress, &address.sin_addr)
        return address
    }

    /// Non-blocking, and no SIGPIPE where the other end has gone.
    private static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func wait(_ fd: Int32, for events: Int16, timeout: TimeInterval) -> Bool {
        var entry = pollfd(fd: fd, events: events, revents: 0)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            let ready = poll(&entry, 1, Int32(max(1, remaining * 1000)))
            if ready < 0, errno == EINTR { continue }
            return ready > 0 && entry.revents & events != 0
        }
    }

    private static func socketError(_ fd: Int32) -> Int32 {
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else {
            return errno
        }
        return error
    }

    /// Whether the device's address leads into a tunnel, FlekDeck's VPN or
    /// LocalDevVPN, rather than out through the Wi-Fi: the address this device
    /// would send from belongs to a utun interface.
    static func isRoutedThroughTunnel() -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            return false
        }
        defer { close(fd) }
        var address = deviceSocketAddress(port: 9)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            return false
        }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            return false
        }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else {
            return false
        }
        defer { freeifaddrs(list) }
        var entry = list
        while let interface = entry {
            if let found = interface.pointee.ifa_addr, found.pointee.sa_family == sa_family_t(AF_INET) {
                let address = found.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                if address == local.sin_addr.s_addr {
                    return String(cString: interface.pointee.ifa_name).hasPrefix("utun")
                }
            }
            entry = interface.pointee.ifa_next
        }
        return false
    }
}

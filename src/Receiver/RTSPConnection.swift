import Foundation
import QuartzCore

nonisolated struct RTSPResponse {
    var status = 0
    var headers: [(name: String, value: String)] = []
    var body = ""

    func all(_ name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    subscript(name: String) -> String? { all(name).first }
}

/// The TCP connection to the camera. Over TCP, RTSP answers and video packets arrive on it one after
/// another; over UDP, the packets come from `udp`.
/// Used by one thread only.
nonisolated final class RTSPConnection {
    enum Message {
        /// `arrival`: when the last byte of the packet was read, in the clock of `CACurrentMediaTime`,
        /// the same one that the display times of the generator use.
        case packet(channel: UInt8, bytes: ArraySlice<UInt8>, arrival: Double)
        case response(RTSPResponse)
    }

    private static let timeout = 5
    private let socket: Int32
    private var buffer: [UInt8] = []
    private var start = 0
    private var lastRead = 0.0
    private var lastPacket = 0.0

    /// Set before the video starts, if it comes over UDP.
    var udp: RTPSockets? {
        didSet { lastPacket = CACurrentMediaTime() }
    }
    private var chunk = [UInt8](repeating: 0, count: 256 * 1024)

    init(host: String, port: String) throws {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, port, &hints, &list) == 0 else { throw RTSPError("The host name of the camera was not resolved") }
        defer { freeaddrinfo(list) }

        var problem = "no address"
        var next = list
        while let address = next?.pointee {
            next = address.ai_next
            let candidate = Darwin.socket(address.ai_family, address.ai_socktype, address.ai_protocol)
            guard candidate >= 0 else { continue }
            let error = Self.connect(candidate, to: address)
            if error == 0 {
                var on: Int32 = 1
                var wait = timeval(tv_sec: Self.timeout, tv_usec: 0)
                setsockopt(candidate, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(candidate, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(candidate, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(candidate, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
                socket = candidate
                buffer.reserveCapacity(1024 * 1024)
                return
            }
            close(candidate)
            problem = String(cString: strerror(error))
            if error == EHOSTUNREACH {
                problem += ". Check System Settings > Privacy & Security > Local Network for this app or the terminal"
            }
        }
        throw RTSPError("No connection to the camera: \(problem)")
    }

    deinit { close(socket) }

    /// Connects, but does not wait longer than `timeout`. Returns 0 or the error.
    private static func connect(_ socket: Int32, to address: addrinfo) -> Int32 {
        let flags = fcntl(socket, F_GETFL)
        _ = fcntl(socket, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(socket, F_SETFL, flags) }
        if Darwin.connect(socket, address.ai_addr, address.ai_addrlen) == 0 { return 0 }
        guard errno == EINPROGRESS else { return errno }
        var wait = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        guard poll(&wait, 1, Int32(timeout * 1000)) > 0 else { return ETIMEDOUT }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &size)
        return error
    }

    func send(_ text: String) throws {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let count = bytes[sent...].withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw RTSPError("The connection to the camera was lost while sending") }
            sent += count
        }
    }

    /// Waits for the next packet or answer.
    func next() throws -> Message {
        while true {
            if let message = try parse() { return message }
            if let udp {
                if let message = try wait(for: udp) { return message }
            } else {
                try read()
            }
        }
    }

    /// The Mac's own address on this connection.
    func localAddress() throws -> sockaddr_storage {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let error = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        guard error == 0 else { throw RTSPError("The connection to the camera was lost") }
        return address
    }

    /// Waits until something arrives over UDP or on the connection. Returns a video packet, or nil
    /// if it was something else.
    private func wait(for udp: RTPSockets) throws -> Message? {
        let left = lastPacket + Double(Self.timeout) - CACurrentMediaTime()
        guard left > 0 else {
            throw RTSPError("No video arrived over UDP for \(Self.timeout) seconds. A firewall may block it; TCP may work")
        }
        var sources = [udp.video, udp.reports, socket].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        guard poll(&sources, nfds_t(sources.count), Int32(left * 1000) + 1) > 0 else { return nil }
        if sources[1].revents != 0 { udp.dropReports() }
        if sources[2].revents != 0 { try read() }
        guard sources[0].revents != 0, let packet = udp.nextPacket() else { return nil }
        lastPacket = packet.arrival
        return .packet(channel: 0, bytes: packet.bytes, arrival: packet.arrival)
    }

    private func read() throws {
        if start > 0 {
            buffer.removeSubrange(..<start)
            start = 0
        }
        while true {
            let count = recv(socket, &chunk, chunk.count, 0)
            lastRead = CACurrentMediaTime()
            if count > 0 {
                buffer.append(contentsOf: chunk[..<count])
                return
            }
            if count == 0 { throw RTSPError("The camera closed the connection") }
            if errno == EINTR { continue }
            if errno == EAGAIN { throw RTSPError("The camera sent nothing for \(Self.timeout) seconds") }
            throw RTSPError("The connection to the camera was lost: \(String(cString: strerror(errno)))")
        }
    }

    private func parse() throws -> Message? {
        let available = buffer.count - start
        guard available >= 4 else { return nil }

        // A packet: "$", channel, length in two bytes, content.
        if buffer[start] == 0x24 {
            let length = Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            guard available >= 4 + length else { return nil }
            let content = start + 4
            let channel = buffer[start + 1]
            start = content + length
            return .packet(channel: channel, bytes: buffer[content..<start], arrival: lastRead)
        }

        // Text: header lines, an empty line, then a body of the length given in the header.
        guard let end = buffer[start...].firstRange(of: [13, 10, 13, 10]) else {
            if available > 65536 { throw RTSPError("The camera sent data that is not RTSP") }
            return nil
        }
        let lines = String(decoding: buffer[start..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var response = RTSPResponse()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            response.headers.append((String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                                     line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        let length = max(0, response["Content-Length"].flatMap { Int($0) } ?? 0)
        guard length < 1_000_000 else { throw RTSPError("The camera sent data that is not RTSP") }
        guard buffer.count >= end.upperBound + length else { return nil }
        response.body = String(decoding: buffer[end.upperBound..<(end.upperBound + length)], as: UTF8.self)
        start = end.upperBound + length

        let first = lines[0].split(separator: " ")
        guard first.first?.hasPrefix("RTSP/") == true else {
            // Not an answer but a request from the camera; there is none that matters here.
            return try parse()
        }
        response.status = first.count > 1 ? Int(first[1]) ?? 0 : 0
        return .response(response)
    }
}

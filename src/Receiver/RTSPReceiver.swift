import Foundation
import os
import QuartzCore

/// Receives the camera's H.265 stream on its own thread and hands over each frame with its times of
/// arrival.
nonisolated final class RTSPReceiver: @unchecked Sendable {
    struct Stream: Sendable {
        var payloadType: UInt8 = 0
        /// Units of `cameraTime` per second.
        var clockRate = 90000.0
        /// VPS, SPS and PPS, if the camera gives them before the stream starts.
        var parameters: [[UInt8]] = []
    }

    struct Counters: Sendable {
        var lostPackets = 0
        var wrongEnds = 0
    }

    private let address: RTSPAddress
    private let transport: RTSPTransport
    private let onStream: @Sendable (Stream) -> Void
    private let onFrame: @Sendable (ReceivedFrame, Counters) -> Void
    private let onEnd: @Sendable ((any Error)?) -> Void
    private let isStopped = OSAllocatedUnfairLock(initialState: false)

    // Used only by the receiving thread.
    private var login: RTSPLogin?
    private var sequence = 0
    private var session: String?

    /// All three are called on the receiving thread and must return quickly. `onEnd` is the last call;
    /// its error is nil after `stop`.
    init(address: RTSPAddress, transport: RTSPTransport, onStream: @escaping @Sendable (Stream) -> Void,
         onFrame: @escaping @Sendable (ReceivedFrame, Counters) -> Void,
         onEnd: @escaping @Sendable ((any Error)?) -> Void) {
        self.address = address
        self.transport = transport
        self.onStream = onStream
        self.onFrame = onFrame
        self.onEnd = onEnd
    }

    func start() {
        let thread = Thread { [self] in
            do {
                try run()
                onEnd(nil)
            } catch {
                onEnd(isStopped.withLock { $0 } ? nil : error)
            }
        }
        thread.name = "RTSP receiver"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() { isStopped.withLock { $0 = true } }

    private func run() throws {
        let connection = try RTSPConnection(host: address.host, port: address.port)
        let options = try request("OPTIONS", address.url, on: connection)
        let canGetParameter = options["Public"]?.uppercased().contains("GET_PARAMETER") == true

        let description = try request("DESCRIBE", address.url, ["Accept: application/sdp"], on: connection)
        let base = description["Content-Base"] ?? description["Content-Location"] ?? address.url
        let (stream, track, whole) = try Self.parse(description.body, base: base)

        let udp = transport == .udp ? try RTPSockets(address: connection.localAddress()) : nil
        let wanted = udp.map { "RTP/AVP;unicast;client_port=\($0.port)-\($0.port + 1)" }
            ?? "RTP/AVP/TCP;unicast;interleaved=0-1"
        let setup = try request("SETUP", track, ["Transport: \(wanted)"], on: connection)
        guard let sessionHeader = setup["Session"] else { throw RTSPError("The camera did not open a session") }
        let sessionParts = sessionHeader.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        session = sessionParts[0]
        let limit = sessionParts.dropFirst().first { $0.lowercased().hasPrefix("timeout=") }
            .flatMap { Double($0.dropFirst(8)) } ?? 60
        let channel = udp == nil ? Self.channel(in: setup["Transport"]) : 0
        connection.udp = udp

        onStream(stream)
        var depacketizer = H265Depacketizer()
        func handle(_ message: RTSPConnection.Message) {
            guard case .packet(channel, let bytes, let arrival) = message else { return }
            for frame in depacketizer.add(bytes, arrival: arrival, payloadType: stream.payloadType) {
                onFrame(frame, Counters(lostPackets: depacketizer.lostPackets, wrongEnds: depacketizer.wrongEnds))
            }
        }
        // The first packets may come before the answer to PLAY.
        _ = try request("PLAY", whole, ["Range: npt=0.000-"], on: connection, meanwhile: handle)

        // The camera ends the session if it hears nothing for `limit` seconds.
        let keepAlive = canGetParameter ? "GET_PARAMETER" : "OPTIONS"
        let pause = max(limit / 2, 5)
        var next = CACurrentMediaTime() + pause
        while !isStopped.withLock({ $0 }) {
            let message = try connection.next()
            handle(message)
            if case .response(let answer) = message, answer.status == 401,
               let login = RTSPLogin(headers: answer.all("WWW-Authenticate")) {
                self.login = login
                next = min(next, CACurrentMediaTime() + 1)   // the password request has expired: ask again
            }
            if CACurrentMediaTime() >= next {
                try send(keepAlive, whole, [], on: connection)
                next = CACurrentMediaTime() + pause
            }
        }
        try? send("TEARDOWN", whole, [], on: connection)
    }

    // MARK: Requests

    private func send(_ method: String, _ url: String, _ headers: [String], on connection: RTSPConnection) throws {
        sequence += 1
        var lines = ["\(method) \(url) RTSP/1.0", "CSeq: \(sequence)", "User-Agent: Latensia"]
        if let user = address.user,
           let authorization = login?.header(method: method, url: url, user: user, password: address.password) {
            lines.append("Authorization: \(authorization)")
        }
        if let session { lines.append("Session: \(session)") }
        try connection.send((lines + headers).joined(separator: "\r\n") + "\r\n\r\n")
    }

    /// Sends a request and waits for its answer. Logs in if the camera asks for it.
    private func request(_ method: String, _ url: String, _ headers: [String] = [], on connection: RTSPConnection,
                         meanwhile: (RTSPConnection.Message) -> Void = { _ in }) throws -> RTSPResponse {
        for attempt in 1...2 {
            try send(method, url, headers, on: connection)
            while true {
                let message = try connection.next()
                guard case .response(let answer) = message else {
                    meanwhile(message)
                    continue
                }
                if let number = answer["CSeq"].flatMap({ Int($0) }), number != sequence { continue }
                if (200..<300).contains(answer.status) { return answer }
                if answer.status == 461 { throw RTSPError("The camera does not send video over \(transport.rawValue)") }
                guard answer.status == 401 else {
                    throw RTSPError("The camera refused \(method): error \(answer.status)")
                }
                guard address.user != nil else { throw RTSPError("The camera asks for a user name and password") }
                guard attempt == 1, let login = RTSPLogin(headers: answer.all("WWW-Authenticate")) else {
                    throw RTSPError("The camera did not accept the user name and password")
                }
                self.login = login
                break
            }
        }
        throw RTSPError("The camera did not accept the user name and password")
    }

    // MARK: Description of the stream

    /// Returns the video stream, the address of its track and the address of the whole presentation.
    private static func parse(_ text: String, base: String) throws -> (Stream, track: String, whole: String) {
        var stream = Stream()
        var codec: String?
        var track: String?
        var whole = base
        var isBeforeMedia = true, isVideo = false

        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("m=") {
                if isVideo { break }   // only the first video track
                isBeforeMedia = false
                isVideo = line.hasPrefix("m=video")
                if isVideo {
                    let parts = line.split(separator: " ")
                    guard parts.count > 3, let type = UInt8(parts[3]) else { throw RTSPError("The camera's description of the video is not valid") }
                    stream.payloadType = type
                }
            } else if line.hasPrefix("a=control:") {
                let value = String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces)
                if isBeforeMedia { whole = join(base, value) }
                if isVideo { track = join(base, value) }
            } else if isVideo, line.hasPrefix("a=rtpmap:\(stream.payloadType) ") {
                let parts = line.split(separator: " ")[1].split(separator: "/")
                codec = parts[0].uppercased()
                if parts.count > 1, let rate = Double(parts[1]), rate > 0 { stream.clockRate = rate }
            } else if isVideo, line.hasPrefix("a=fmtp:\(stream.payloadType) ") {
                for part in line.drop(while: { $0 != " " }).components(separatedBy: ";") {
                    let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                    guard pair.count == 2, ["sprop-vps", "sprop-sps", "sprop-pps"].contains(pair[0].lowercased()) else { continue }
                    stream.parameters += pair[1].split(separator: ",").compactMap { Data(base64Encoded: String($0)).map(Array.init) }
                }
            }
        }
        guard stream.payloadType != 0 || codec != nil else { throw RTSPError("The camera offers no video") }
        guard codec == "H265" || codec == "HEVC" else {
            throw RTSPError("The camera sends \(codec ?? "an unknown format"), only H.265 is supported")
        }
        return (stream, track ?? base, whole)
    }

    private static func join(_ base: String, _ control: String) -> String {
        if control == "*" || control.isEmpty { return base }
        if control.lowercased().hasPrefix("rtsp://") { return control }
        return base.hasSuffix("/") || control.hasPrefix("/") ? base + control : base + "/" + control
    }

    /// The camera may choose another channel for the video than the one asked for.
    private static func channel(in transport: String?) -> UInt8 {
        transport?.components(separatedBy: ";").first { $0.hasPrefix("interleaved=") }
            .flatMap { UInt8($0.dropFirst(12).prefix { $0.isNumber }) } ?? 0
    }
}

import Foundation
import QuartzCore

/// How the video comes from the camera.
nonisolated enum RTSPTransport: String, CaseIterable, Identifiable, Sendable {
    /// A lost packet damages a frame, but does not delay the ones after it.
    case udp = "UDP"
    /// Over the RTSP connection. Nothing is lost, but everything after a lost packet waits for it.
    case tcp = "TCP"

    var id: Self { self }
}

/// The two UDP ports for one video: an even one for the video, the next one for its reports (RTCP).
nonisolated final class RTPSockets {
    let video: Int32
    let reports: Int32
    let port: UInt16
    private var packet = [UInt8](repeating: 0, count: 65536)

    /// `address`: the Mac's own address on the connection to the camera.
    init(address: sockaddr_storage) throws {
        for _ in 0..<100 {
            guard let first = Self.open(address, port: 0) else { break }
            if first.port % 2 == 0, let second = Self.open(address, port: first.port + 1) {
                (video, reports, port) = (first.socket, second.socket, first.port)
                return
            }
            close(first.socket)
        }
        throw RTSPError("No free UDP ports for the video")
    }

    deinit {
        close(video)
        close(reports)
    }

    /// The next video packet and when it was read, or nil if there is none now.
    func nextPacket() -> (bytes: ArraySlice<UInt8>, arrival: Double)? {
        let count = recv(video, &packet, packet.count, MSG_DONTWAIT)
        let arrival = CACurrentMediaTime()
        return count > 0 ? (packet[..<count], arrival) : nil
    }

    /// The reports are not used, but have to be taken out.
    func dropReports() {
        var report = [UInt8](repeating: 0, count: 2048)
        while recv(reports, &report, report.count, MSG_DONTWAIT) > 0 {}
    }

    private static func open(_ address: sockaddr_storage, port: UInt16) -> (socket: Int32, port: UInt16)? {
        let socket = Darwin.socket(Int32(address.ss_family), SOCK_DGRAM, 0)
        guard socket >= 0 else { return nil }
        // Room for a whole key frame that arrives at once.
        var size: Int32 = 4 * 1024 * 1024
        setsockopt(socket, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))

        var address = address
        var length = socklen_t(address.ss_len)
        // The port is in the same place for IPv4 and IPv6.
        withUnsafeMutableBytes(of: &address) { $0.storeBytes(of: port.bigEndian, toByteOffset: 2, as: UInt16.self) }
        let isOpen = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard isOpen else {
            close(socket)
            return nil
        }
        let bound = withUnsafeBytes(of: &address) { UInt16(bigEndian: $0.load(fromByteOffset: 2, as: UInt16.self)) }
        return (socket, bound)
    }
}

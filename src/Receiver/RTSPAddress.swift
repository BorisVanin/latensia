import CryptoKit
import Foundation

nonisolated struct RTSPError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// An rtsp:// address, with the user name and password taken out of it, so that they are never part
/// of a request line, a message or a log.
nonisolated struct RTSPAddress: Sendable {
    let host: String
    let port: String
    /// The address without user name and password.
    let url: String
    let user: String?
    let password: String

    init(_ text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("rtsp://") else { throw RTSPError("The address must start with rtsp://") }
        let rest = text.dropFirst(7)
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var server = rest[..<slash]
        let path = rest[slash...]

        if let at = server.lastIndex(of: "@") {
            let login = server[..<at].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            user = login[0].removingPercentEncoding ?? login[0]
            let secret = login.count > 1 ? login[1] : ""
            password = secret.removingPercentEncoding ?? secret
            server = server[server.index(after: at)...]
        } else {
            // Do not guess: a "/" in the password would otherwise end up in the request.
            guard !path.contains("@") else {
                throw RTSPError("Write special characters in the password as %XX, for example / as %2F")
            }
            user = nil
            password = ""
        }

        let bracket = server.lastIndex(of: "]")
        if let colon = server.lastIndex(of: ":"), bracket.map({ colon > $0 }) ?? true {
            host = server[..<colon].trimmingCharacters(in: ["[", "]"])
            port = String(server[server.index(after: colon)...])
        } else {
            host = server.trimmingCharacters(in: ["[", "]"])
            port = "554"
        }
        guard !host.isEmpty, UInt16(port) != nil else { throw RTSPError("The address has no valid host or port") }
        url = "rtsp://" + server + path
    }
}

/// Answers the camera's request for a password (Digest with MD5 or SHA-256, or Basic).
nonisolated struct RTSPLogin {
    private var values: [String: String] = [:]
    private var isDigest = false
    private var count = 0

    /// `headers`: all WWW-Authenticate headers of the camera's answer.
    init?(headers: [String]) {
        for header in headers where header.lowercased().hasPrefix("digest") {
            let values = Self.parse(header.dropFirst(6))
            if ["MD5", "SHA-256"].contains(values["algorithm"]?.uppercased() ?? "MD5") {
                self.values = values
                isDigest = true
                return
            }
        }
        guard headers.contains(where: { $0.lowercased().hasPrefix("basic") }) else { return nil }
    }

    mutating func header(method: String, url: String, user: String, password: String) -> String {
        guard isDigest else {
            return "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        }
        let realm = values["realm"] ?? "", nonce = values["nonce"] ?? ""
        let first = hash("\(user):\(realm):\(password)")
        let second = hash("\(method):\(url)")
        var text = "Digest username=\"\(user)\", realm=\"\(realm)\", nonce=\"\(nonce)\", uri=\"\(url)\""
        let methods = values["qop"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        if methods.contains("auth") {
            count += 1
            let number = String(format: "%08x", count)
            let own = String(format: "%016llx", UInt64.random(in: .min ... .max))
            let response = hash("\(first):\(nonce):\(number):\(own):auth:\(second)")
            text += ", response=\"\(response)\", qop=auth, nc=\(number), cnonce=\"\(own)\""
        } else {
            text += ", response=\"\(hash("\(first):\(nonce):\(second)"))\""
        }
        if let algorithm = values["algorithm"] { text += ", algorithm=\(algorithm)" }
        if let opaque = values["opaque"] { text += ", opaque=\"\(opaque)\"" }
        return text
    }

    private func hash(_ text: String) -> String {
        let data = Data(text.utf8)
        let bytes = values["algorithm"]?.uppercased() == "SHA-256"
            ? Array(SHA256.hash(data: data)) : Array(Insecure.MD5.hash(data: data))
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// name=value or name="value", separated by commas; a quoted value may contain commas.
    private static func parse(_ text: Substring) -> [String: String] {
        var result: [String: String] = [:]
        var name = "", value = "", isValue = false, isQuoted = false
        for character in text + "," {
            if character == "\"" {
                isQuoted.toggle()
            } else if character == ",", !isQuoted {
                result[name.trimmingCharacters(in: .whitespaces).lowercased()] = value.trimmingCharacters(in: .whitespaces)
                (name, value, isValue) = ("", "", false)
            } else if character == "=", !isValue {
                isValue = true
            } else if isValue {
                value.append(character)
            } else {
                name.append(character)
            }
        }
        return result
    }
}

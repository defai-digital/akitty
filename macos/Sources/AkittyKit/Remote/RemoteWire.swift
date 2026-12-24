import Foundation
import CryptoKit

/// One HTTP/1.1 request parsed off the remote-control listener.
struct RemoteHTTPRequest: Equatable, Sendable {
    let method: String
    /// Origin-form path with any query stripped.
    let path: String
    /// Header values keyed by their lowercased names; duplicates are joined with ", ".
    let headers: [String: String]
    let body: Data
}

enum RemoteHTTPParse: Equatable {
    case incomplete
    case request(RemoteHTTPRequest, consumed: Int)
    case invalid(String)
}

enum RemoteHTTP {
    private static let crlfcrlf: [UInt8] = [0x0d, 0x0a, 0x0d, 0x0a]
    private static let maxPathBytes = 256
    /// Headers that must appear at most once; browsers and the client never repeat them.
    private static let uniqueHeaders: Set<String> = ["host", "content-length", "cookie", "origin"]

    /// Parse one request from the front of `buffer`. Anything malformed fails closed
    /// with `.invalid` rather than guessing, because the parser is the first thing an
    /// untrusted tunnel peer reaches.
    static func parse(_ buffer: Data, maxHeaderBytes: Int = 8192, maxBodyBytes: Int = 4096) -> RemoteHTTPParse {
        let bytes = Array(buffer)
        let terminator = find(crlfcrlf, in: bytes)
        guard let terminator else {
            return bytes.count > maxHeaderBytes ? .invalid("headers too large") : .incomplete
        }
        guard terminator <= maxHeaderBytes else { return .invalid("headers too large") }
        let headerBlock = bytes[..<terminator]
        guard let text = String(bytes: headerBlock, encoding: .utf8) else { return .invalid("headers are not UTF-8") }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return .invalid("missing request line") }
        guard let (method, target) = parseRequestLine(requestLine) else { return .invalid("bad request line") }
        guard let path = parseTarget(target) else { return .invalid("bad path") }

        var headers: [String: String] = [:]
        var contentLength = 0
        for line in lines.dropFirst() {
            guard !line.isEmpty else { return .invalid("empty header line") }
            guard let first = line.utf8.first, first != 0x20, first != 0x09 else { return .invalid("obs-fold header") }
            guard let colon = line.firstIndex(of: ":") else { return .invalid("header without colon") }
            let name = String(line[..<colon]).lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy(isTokenByte) else { return .invalid("bad header name") }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard value.utf8.allSatisfy({ ($0 >= 0x20 && $0 != 0x7f) || $0 == 0x09 }) else { return .invalid("bad header value") }
            if name == "transfer-encoding" { return .invalid("transfer-encoding is unsupported") }
            if uniqueHeaders.contains(name), headers[name] != nil { return .invalid("duplicate \(name) header") }
            switch name {
            case "content-length":
                guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), value.utf8.count <= 18,
                      let length = Int(value) else { return .invalid("bad content-length") }
                guard length <= maxBodyBytes else { return .invalid("body too large") }
                contentLength = length
                headers[name] = value
            default:
                // Repeated ordinary headers carry a comma-separated list per RFC 7230.
                headers[name] = headers[name].map { $0 + ", " + value } ?? value
            }
        }

        let bodyStart = terminator + crlfcrlf.count
        guard bytes.count - bodyStart >= contentLength else { return .incomplete }
        let body = Data(bytes[bodyStart..<(bodyStart + contentLength)])
        let request = RemoteHTTPRequest(method: method, path: path, headers: headers, body: body)
        return .request(request, consumed: bodyStart + contentLength)
    }

    /// Build a response with the security headers every remote-control reply carries.
    static func response(status: Int, reason: String, contentType: String?, body: Data, extraHeaders: [(String, String)] = []) -> Data {
        precondition(!reason.contains("\r") && !reason.contains("\n"), "reason must not contain CR or LF")
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        if let contentType {
            precondition(!contentType.contains("\r") && !contentType.contains("\n"), "content type must not contain CR or LF")
            head += "Content-Type: \(contentType)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Referrer-Policy: no-referrer\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "X-Frame-Options: DENY\r\n"
        head += "Cross-Origin-Opener-Policy: same-origin\r\n"
        head += "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n"
        for (name, value) in extraHeaders {
            precondition(!name.isEmpty && !name.contains("\r") && !name.contains("\n"), "header name must not contain CR or LF")
            precondition(!value.contains("\r") && !value.contains("\n"), "header value must not contain CR or LF")
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    private static func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for start in 0...(haystack.count - needle.count) where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return start
        }
        return nil
    }

    private static func parseRequestLine(_ line: String) -> (String, String)? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" else { return nil }
        let method = String(parts[0])
        guard !method.isEmpty, method.utf8.allSatisfy(isTokenByte) else { return nil }
        return (method, String(parts[1]))
    }

    private static func parseTarget(_ target: String) -> String? {
        guard target.hasPrefix("/") else { return nil }
        guard target.utf8.allSatisfy({ $0 > 0x20 && $0 != 0x7f }) else { return nil }
        let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
        guard path.utf8.count <= maxPathBytes else { return nil }
        return String(path)
    }

    /// RFC 7230 tchar.
    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5a, 0x61...0x7a: return true
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2a, 0x2b, 0x2d, 0x2e, 0x5e, 0x5f, 0x60, 0x7c, 0x7e: return true
        default: return false
        }
    }
}

enum RemoteWebSocket {
    private static let acceptGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    /// RFC 6455 handshake accept value; nil unless the key is exactly 16 base64 bytes.
    static func acceptValue(forKey key: String) -> String? {
        guard let decoded = Data(base64Encoded: key), decoded.count == 16 else { return nil }
        let digest = Insecure.SHA1.hash(data: Data((key + acceptGUID).utf8))
        return Data(digest).base64EncodedString()
    }

    static func upgradeResponse(acceptValue: String) -> Data {
        precondition(!acceptValue.contains("\r") && !acceptValue.contains("\n"), "accept value must not contain CR or LF")
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptValue)\r\n\r\n"
        return Data(head.utf8)
    }

    static func isUpgrade(_ request: RemoteHTTPRequest) -> Bool {
        guard request.method == "GET", request.body.isEmpty else { return false }
        guard request.headers["upgrade"]?.lowercased() == "websocket" else { return false }
        guard request.headers["sec-websocket-version"] == "13" else { return false }
        let connection = request.headers["connection"] ?? ""
        let tokens = connection.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        return tokens.contains("upgrade")
    }

    enum Opcode: UInt8 {
        case continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10
    }

    enum Decode: Equatable {
        case incomplete
        case frame(Opcode, Data, consumed: Int)
        case failure(UInt16)
    }

    /// Decode one client frame. Client frames must be masked and unfragmented; the remote
    /// protocol carries only single text and binary frames, so anything else closes with the
    /// closest RFC 6455 status code.
    static func decode(_ buffer: Data, maxPayload: Int = 65536) -> Decode {
        let bytes = Array(buffer)
        guard bytes.count >= 2 else { return .incomplete }
        let first = bytes[0], second = bytes[1]
        let fin = first & 0x80 != 0
        let rsv = first & 0x70
        let opcodeBits = first & 0x0f
        let masked = second & 0x80 != 0
        let length7 = Int(second & 0x7f)
        if rsv != 0 { return .failure(1002) }
        if !fin { return .failure(1002) }
        if !masked { return .failure(1002) }
        let opcode: Opcode
        switch opcodeBits {
        case 0: return .failure(1003)
        case 1: opcode = .text
        case 2: opcode = .binary
        case 8: opcode = .close
        case 9: opcode = .ping
        case 10: opcode = .pong
        default: return .failure(1002)
        }
        let isControl = opcode == .close || opcode == .ping || opcode == .pong
        if isControl, length7 > 125 { return .failure(1002) }
        guard maxPayload >= 0 else { return .failure(1009) }
        var offset = 2
        let payloadLength: UInt64
        if length7 < 126 {
            payloadLength = UInt64(length7)
        } else if length7 == 126 {
            guard bytes.count >= offset + 2 else { return .incomplete }
            payloadLength = UInt64(bytes[offset]) << 8 | UInt64(bytes[offset + 1])
            offset += 2
        } else {
            guard bytes.count >= offset + 8 else { return .incomplete }
            var value: UInt64 = 0
            for index in 0..<8 { value = value << 8 | UInt64(bytes[offset + index]) }
            offset += 8
            guard value & 0x8000_0000_0000_0000 == 0 else { return .failure(1002) }
            payloadLength = value
        }
        guard payloadLength <= UInt64(maxPayload) else { return .failure(1009) }
        guard bytes.count >= offset + 4 else { return .incomplete }
        let mask = Array(bytes[offset..<(offset + 4)])
        offset += 4
        let length = Int(payloadLength)
        guard length <= bytes.count - offset else { return .incomplete }
        var payload = Data(count: length)
        for index in 0..<length { payload[index] = bytes[offset + index] ^ mask[index & 3] }
        if opcode == .text, String(data: payload, encoding: .utf8) == nil { return .failure(1007) }
        return .frame(opcode, payload, consumed: offset + length)
    }

    /// Encode one unmasked FIN server frame.
    static func encode(_ opcode: Opcode, _ payload: Data) -> Data {
        var frame = Data()
        frame.append(0x80 | opcode.rawValue)
        let count = payload.count
        if count <= 125 {
            frame.append(UInt8(count))
        } else if count <= 65535 {
            frame.append(126)
            frame.append(UInt8(count >> 8))
            frame.append(UInt8(count & 0xff))
        } else {
            frame.append(127)
            let value = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
            }
        }
        frame.append(payload)
        return frame
    }

    static func closePayload(code: UInt16, reason: String) -> Data {
        var bytes = [UInt8(code >> 8), UInt8(code & 0xff)]
        // Control frame payloads are capped at 125 bytes; never cut a UTF-8 scalar in half.
        var reasonBytes = Array(reason.utf8.prefix(123))
        while !reasonBytes.isEmpty, String(bytes: reasonBytes, encoding: .utf8) == nil { reasonBytes.removeLast() }
        bytes.append(contentsOf: reasonBytes)
        return Data(bytes)
    }
}
